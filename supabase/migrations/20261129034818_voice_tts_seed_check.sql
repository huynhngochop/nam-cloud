-- Migration đã áp thẳng vào database production ngày 29/11/2026 (ngoài repo).
-- Chép nguyên văn từ supabase_migrations.schema_migrations để lịch sử repo khớp database.

alter table voice.jobs drop constraint jobs_status_check;
alter table voice.jobs add constraint jobs_status_check
  check (status in ('pending','running','check','done','failed','obsolete'));
alter table voice.jobs add column if not exists score real;
alter table voice.jobs add column if not exists best_score real;
alter table voice.jobs add column if not exists best_path text;
alter table voice.jobs add column if not exists heard text;
create index if not exists jobs_check on voice.jobs (next_at) where status = 'check';

insert into voice.state values ('seeded_at', to_jsonb('2000-01-01'::timestamptz)) on conflict do nothing;
update voice.state set value = value || '{"check_min": 0.85, "check_prefer": ["3.5-flash", "flash"]}'::jsonb
 where key = 'config';

create or replace function public.nc_voice_seed(p_app text, p_jobs jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_up int; v_old int;
begin
  insert into voice.jobs (id, app, item_id, part, parts, kind, item_hash, script, cue_ids, priority)
  select j->>'id', p_app, j->>'item', (j->>'part')::int, (j->>'parts')::int, j->>'kind', j->>'hash', j->>'script',
         array(select jsonb_array_elements_text(j->'cues')::int), (j->>'priority')::int
    from jsonb_array_elements(p_jobs) j
  on conflict (id) do update set
     status = case when voice.jobs.item_hash = excluded.item_hash and voice.jobs.script = excluded.script
                        and voice.jobs.status not in ('obsolete', 'failed')
                   then voice.jobs.status else 'pending' end,
     tries  = case when voice.jobs.item_hash = excluded.item_hash and voice.jobs.script = excluded.script
                        and voice.jobs.status not in ('obsolete', 'failed')
                   then voice.jobs.tries else 0 end,
     best_score = case when voice.jobs.script = excluded.script then voice.jobs.best_score end,
     best_path  = case when voice.jobs.script = excluded.script then voice.jobs.best_path end,
     next_at = case when voice.jobs.script = excluded.script then voice.jobs.next_at else now() end,
     item_hash = excluded.item_hash, script = excluded.script, cue_ids = excluded.cue_ids,
     parts = excluded.parts, kind = excluded.kind, priority = excluded.priority, updated_at = now();
  get diagnostics v_up = row_count;
  update voice.jobs set status = 'obsolete', updated_at = now()
   where app = p_app and status <> 'obsolete'
     and id not in (select j->>'id' from jsonb_array_elements(p_jobs) j);
  get diagnostics v_old = row_count;
  update voice.state set value = to_jsonb(now()) where key = 'seeded_at';
  return jsonb_build_object('upserted', v_up, 'obsolete', v_old);
end $$;

create or replace function public.nc_voice_seed_due()
returns boolean language sql stable security definer set search_path = '' as $$
  select (value #>> '{}')::timestamptz < now() - interval '6 hours' from voice.state where key = 'seeded_at';
$$;

create or replace function public.nc_voice_done(p_id text, p_path text, p_bytes int, p_ms int, p_model text, p_voice text)
returns void language sql security definer set search_path = '' as $$
  update voice.jobs set status = 'check', audio_path = p_path, bytes = p_bytes, ms = p_ms, model = p_model,
         voice_name = p_voice, error = null, next_at = now(), updated_at = now() where id = p_id;
$$;

create or replace function public.nc_voice_next_check()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare j voice.jobs; v_cfg jsonb;
begin
  select * into j from voice.jobs where status = 'check' and next_at <= now()
   order by priority, id limit 1 for update skip locked;
  if not found then return null; end if;
  update voice.jobs set next_at = now() + interval '10 minutes' where id = j.id;
  select value into v_cfg from voice.state where key = 'config';
  return jsonb_build_object('id', j.id, 'script', j.script, 'path', j.audio_path, 'tries', j.tries,
                            'best_score', j.best_score, 'config', v_cfg);
end $$;

create or replace function public.nc_voice_checked(p_id text, p_score real, p_heard text, p_path text,
                                                   p_retry_at timestamptz default null)
returns text language plpgsql security definer set search_path = '' as $$
declare j voice.jobs; v_min real; v_max int; v_best real; v_status text;
begin
  select * into j from voice.jobs where id = p_id for update;
  if not found or j.status <> 'check' then return 'skip'; end if;
  if p_score is null then
    update voice.jobs set next_at = coalesce(p_retry_at, now() + interval '5 minutes'), updated_at = now() where id = p_id;
    return 'later';
  end if;
  select coalesce((value->>'check_min')::real, 0.85), coalesce((value->>'max_tries')::int, 6)
    into v_min, v_max from voice.state where key = 'config';
  v_best := greatest(coalesce(j.best_score, -1), p_score);
  if p_score >= v_min then
    v_status := 'done';
  elsif j.tries >= v_max then
    v_status := 'done';
  else
    v_status := 'pending';
  end if;
  update voice.jobs set
     status = v_status, score = p_score, heard = left(p_heard, 2000),
     best_score = v_best,
     best_path = case when p_score >= coalesce(j.best_score, -1) then p_path else j.best_path end,
     audio_path = case when v_status = 'done' and p_score < coalesce(j.best_score, -1) then j.best_path else j.audio_path end,
     score_note_dummy = null
   where false;
  update voice.jobs set
     status = v_status, score = case when v_status = 'done' and p_score < coalesce(j.best_score, -1) then j.best_score else p_score end,
     heard = left(p_heard, 2000),
     best_score = v_best,
     best_path = case when p_score >= coalesce(j.best_score, -1) then p_path else j.best_path end,
     audio_path = case when v_status = 'done' and p_score < coalesce(j.best_score, -1) then j.best_path else j.audio_path end,
     error = case when v_status = 'pending' then format('lệch chữ: %s', round(p_score::numeric, 2)) end,
     next_at = now(), updated_at = now()
   where id = p_id;
  return v_status;
end $$;

create or replace function public.nc_voice_manifest(p_app text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'updated', now(),
    'total', (select count(*) from voice.jobs where app = p_app and status <> 'obsolete'),
    'done',  (select count(*) from voice.jobs where app = p_app and status = 'done'),
    'failed',(select count(*) from voice.jobs where app = p_app and status = 'failed'),
    'paused_until', (select value from voice.state where key = 'paused_until'),
    'jobs', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'item', item_id, 'part', part, 'parts', parts,
                       'hash', item_hash, 'cues', cue_ids, 'file', audio_path, 'bytes', bytes, 'ms', ms,
                       'model', model, 'voice', voice_name, 'priority', priority, 'score', score) order by item_id, part)
                      from voice.jobs where app = p_app and status = 'done'), '[]'::jsonb));
$$;

revoke all on function public.nc_voice_seed(text, jsonb), public.nc_voice_seed_due(), public.nc_voice_manifest(text),
  public.nc_voice_next_check(), public.nc_voice_checked(text, real, text, text, timestamptz) from public, anon, authenticated;
grant execute on function public.nc_voice_seed(text, jsonb), public.nc_voice_seed_due(), public.nc_voice_manifest(text),
  public.nc_voice_next_check(), public.nc_voice_checked(text, real, text, text, timestamptz) to service_role;

select cron.alter_job((select jobid from cron.job where jobname = 'voice-tts'), command := $cmd$
  select private.kick('voice-tts')
   where exists (select 1 from voice.jobs where status = 'check' and next_at <= now())
      or ((select (value #>> '{}')::timestamptz from voice.state where key = 'paused_until') <= now()
          and exists (select 1 from voice.jobs where status in ('pending','running') and next_at <= now()))
      or (select (value #>> '{}')::timestamptz from voice.state where key = 'seeded_at') < now() - interval '6 hours'
$cmd$);
