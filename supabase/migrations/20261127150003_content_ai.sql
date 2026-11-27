-- =============================================================
-- nam-core · 0004 content + AI enrichment pipeline
--
-- topics  → what to generate, how many per run, auto-approve or not
-- prompts → versioned prompt + JSON response schema (editable w/o deploy)
-- items   → generated content, embedding for de-duplication, review status
-- releases→ published bundles (Storage: content/<app>/...)
-- queue   → pgmq 'ai_jobs' (one message = one topic run)
-- =============================================================

create table content.prompts (
  key        text primary key,
  version    int  not null default 1,
  system     text not null,
  template   text not null,         -- {{topic}} {{brief}} {{count}} {{avoid}}
  schema     jsonb not null,        -- Gemini responseSchema
  updated_at timestamptz not null default now()
);

create table content.topics (
  id           int generated always as identity primary key,
  app_id       text not null references core.apps(id),
  kind         text not null,               -- tip | guide | explain ...
  topic        text not null,
  brief        text not null,
  prompt_key   text not null references content.prompts(key),
  per_run      int  not null default 5 check (per_run between 1 and 10),
  auto_approve boolean not null default false,
  enabled      boolean not null default true,
  last_run_at  timestamptz,
  unique (app_id, topic)
);

create table content.items (
  id            uuid primary key default gen_random_uuid(),
  app_id        text not null references core.apps(id),
  topic_id      int  references content.topics(id) on delete set null,
  kind          text not null,
  topic         text not null,
  title         text not null check (char_length(title) between 4 and 160),
  body          jsonb not null,
  tags          text[] not null default '{}',
  lang          text not null default 'vi',
  status        text not null default 'draft'
                check (status in ('draft','approved','rejected','published','archived')),
  source        text not null default 'ai' check (source in ('ai','human','import')),
  model         text,
  prompt_version int,
  embedding     extensions.vector(768),
  review_note   text,
  reviewed_by   uuid references auth.users(id),
  reviewed_at   timestamptz,
  release_version int,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);
create index items_app_status_idx on content.items (app_id, status, created_at);
create index items_embedding_idx on content.items
  using hnsw (embedding extensions.vector_cosine_ops);
create index items_title_trgm_idx on content.items
  using gin (title extensions.gin_trgm_ops);

create table content.releases (
  app_id     text not null references core.apps(id),
  version    int  not null,
  kind       text not null default 'delta' check (kind in ('delta','full')),
  item_count int  not null,
  path       text not null,
  sha256     text not null,
  bytes      int  not null,
  created_at timestamptz not null default now(),
  primary key (app_id, kind, version)
);

alter table content.prompts  enable row level security;
alter table content.topics   enable row level security;
alter table content.items    enable row level security;
alter table content.releases enable row level security;

select pgmq.create('ai_jobs');

-- ---------- review queue (open in Table Editor / admin app) ----------
create view content.review_queue with (security_invoker = true) as
select id, app_id, topic, title, body, tags, model, created_at
from content.items where status = 'draft' order by created_at;

-- =============================================================
-- Scheduler side (SQL only, runs inside pg_cron)
-- =============================================================
create or replace function private.enqueue_ai_jobs() returns int
language plpgsql security definer set search_path = '' as $$
declare
  v_budget int := coalesce((private.setting('llm') ->> 'daily_item_budget')::int, 120);
  v_today  int;
  v_n int := 0; t record;
begin
  select count(*) into v_today from content.items
  where source = 'ai' and created_at > now() - interval '24 hours';

  for t in select * from content.topics where enabled order by last_run_at nulls first loop
    exit when v_today + t.per_run > v_budget;
    perform pgmq.send('ai_jobs', jsonb_build_object('topic_id', t.id, 'attempt', 1));
    v_today := v_today + t.per_run; v_n := v_n + 1;
  end loop;
  return v_n;
end $$;

-- Calls an Edge Function only when there is work → saves invocations.
create or replace function private.kick(p_function text, p_only_if_queue text default null)
returns bigint
language plpgsql security definer set search_path = '' as $$
declare v_url text; v_secret text; v_len bigint;
begin
  if p_only_if_queue is not null then
    select queue_length into v_len from pgmq.metrics(p_only_if_queue);
    if coalesce(v_len, 0) = 0 then return null; end if;
  end if;
  select decrypted_secret into v_url    from vault.decrypted_secrets where name = 'project_url';
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'cron_secret';
  return net.http_post(
    url := v_url || '/functions/v1/' || p_function,
    headers := jsonb_build_object('Content-Type','application/json','x-cron-secret', v_secret),
    body := '{}'::jsonb,
    timeout_milliseconds := 5000);
end $$;

-- =============================================================
-- Worker RPCs — service_role only (used by Edge Functions)
-- =============================================================
create or replace function public.nc_verify_cron(p_secret text) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from vault.decrypted_secrets
                 where name = 'cron_secret' and decrypted_secret = p_secret)
$$;

create or replace function public.nc_ai_read(p_n int default 3, p_vt int default 300)
returns table (msg_id bigint, read_ct int, message jsonb)
language sql security definer set search_path = '' as $$
  select msg_id, read_ct, message from pgmq.read('ai_jobs', p_vt, p_n)
$$;

create or replace function public.nc_ai_ack(p_msg_id bigint) returns boolean
language sql security definer set search_path = '' as $$
  select pgmq.delete('ai_jobs', p_msg_id)
$$;

create or replace function public.nc_ai_fail(p_msg_id bigint, p_read_ct int) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if p_read_ct >= 3 then      -- give up after 3 tries
    perform pgmq.archive('ai_jobs', p_msg_id);
  end if;                      -- else message re-appears after visibility timeout
end $$;

-- Everything the worker needs for one topic run.
create or replace function public.nc_ai_context(p_topic_id int) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'topic',  to_jsonb(t),
    'prompt', to_jsonb(p),
    'llm',    private.setting('llm'),
    'avoid',  coalesce((select jsonb_agg(title) from (
                select title from content.items
                where app_id = t.app_id and topic_id = t.id
                  and status <> 'rejected'
                order by created_at desc limit 80) x), '[]'::jsonb))
  from content.topics t join content.prompts p on p.key = t.prompt_key
  where t.id = p_topic_id
$$;

-- Insert generated items; drop near-duplicates (cosine similarity).
-- p_items: [{title, body, tags, embedding:[...768]}]
create or replace function public.nc_ai_insert(
  p_topic_id int, p_model text, p_items jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  t content.topics; p content.prompts;
  v_thr float8 := coalesce((private.setting('dedupe') ->> 'similarity_threshold')::float8, 0.90);
  it jsonb; v_emb extensions.vector; v_sim float8;
  v_ins int := 0; v_dup int := 0;
begin
  select * into t from content.topics where id = p_topic_id;
  select * into p from content.prompts where key = t.prompt_key;

  for it in select * from jsonb_array_elements(p_items) loop
    v_emb := case when it ? 'embedding' and jsonb_typeof(it->'embedding') = 'array'
                  then (it->>'embedding')::extensions.vector end;
    v_sim := 0;
    if v_emb is not null then
      select 1 - (i.embedding operator(extensions.<=>) v_emb) into v_sim
      from content.items i
      where i.app_id = t.app_id and i.embedding is not null and i.status <> 'rejected'
      order by i.embedding operator(extensions.<=>) v_emb limit 1;
    end if;
    -- cheap textual guard as well
    if coalesce(v_sim, 0) >= v_thr or exists (
        select 1 from content.items i
        where i.app_id = t.app_id
          and extensions.similarity(i.title, it->>'title') > 0.8) then
      v_dup := v_dup + 1; continue;
    end if;

    insert into content.items (app_id, topic_id, kind, topic, title, body, tags,
                               status, source, model, prompt_version, embedding)
    values (t.app_id, t.id, t.kind, t.topic, it->>'title', it->'body',
            coalesce(array(select jsonb_array_elements_text(it->'tags')), '{}'),
            case when t.auto_approve then 'approved' else 'draft' end,
            'ai', p_model, p.version, v_emb);
    v_ins := v_ins + 1;
  end loop;

  update content.topics set last_run_at = now() where id = p_topic_id;
  return jsonb_build_object('inserted', v_ins, 'duplicates', v_dup);
end $$;

create or replace function public.nc_ai_log(
  p_app text, p_provider text, p_model text, p_purpose text,
  p_in int, p_out int, p_ok boolean, p_error text) returns void
language sql security definer set search_path = '' as $$
  insert into core.ai_usage (app_id, provider, model, purpose, tokens_in, tokens_out, ok, error)
  values (p_app, p_provider, p_model, p_purpose, p_in, p_out, p_ok, left(p_error, 500))
$$;

-- ---------- publishing ----------
create or replace function public.nc_publish_pending() returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'app_id', app_id,
    'next_version', (select coalesce(max(version), 0) + 1 from content.releases r where r.app_id = i.app_id and r.kind = 'delta'),
    'count', n)), '[]'::jsonb)
  from (select app_id, count(*) n from content.items where status = 'approved' group by app_id) i
$$;

-- Item shape shipped to devices (no embeddings, no review data).
create or replace function public.nc_publish_items(p_app text, p_only_approved boolean)
returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', id, 'kind', kind, 'topic', topic, 'title', title, 'body', body,
    'tags', tags, 'updated_at', updated_at) order by created_at), '[]'::jsonb)
  from content.items
  where app_id = p_app
    and status = any (case when p_only_approved then array['approved']
                           else array['approved','published'] end)
$$;

create or replace function public.nc_publish_commit(
  p_app text, p_version int, p_kind text, p_count int,
  p_path text, p_sha text, p_bytes int, p_ids uuid[] default '{}') returns void
language plpgsql security definer set search_path = '' as $$
begin
  insert into content.releases (app_id, version, kind, item_count, path, sha256, bytes)
  values (p_app, p_version, p_kind, p_count, p_path, p_sha, p_bytes);
  if p_kind = 'delta' then
    update content.items set status = 'published', release_version = p_version, updated_at = now()
    where app_id = p_app and status = 'approved' and id = any (p_ids);
  end if;
end $$;

create or replace function public.nc_publish_manifest(p_app text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'app', p_app,
    'latest', coalesce(max(version) filter (where kind = 'delta'), 0),
    'generated_at', now(),
    'full', (select jsonb_build_object('version', version, 'path', path, 'sha256', sha256, 'bytes', bytes)
             from content.releases where app_id = p_app and kind = 'full'
             order by version desc limit 1),
    'deltas', coalesce((select jsonb_agg(jsonb_build_object(
                 'version', version, 'path', path, 'sha256', sha256, 'count', item_count)
                 order by version)
               from (select * from content.releases
                     where app_id = p_app and kind = 'delta'
                     order by version desc limit 60) d), '[]'::jsonb))
  from content.releases where app_id = p_app
$$;

-- ---------- human review (admins, from any client) ----------
create or replace function public.nc_review(p_ids uuid[], p_status text, p_note text default null)
returns int
language plpgsql security definer set search_path = '' as $$
declare v int;
begin
  if not private.is_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  if p_status not in ('approved','rejected','archived') then raise exception 'bad_status'; end if;
  update content.items
     set status = p_status, review_note = p_note, reviewed_by = private.uid(),
         reviewed_at = now(), updated_at = now()
   where id = any (p_ids) and status in ('draft','approved','published');
  get diagnostics v = row_count;
  return v;
end $$;

grant execute on function public.nc_review(uuid[], text, text) to authenticated;

do $$
declare f text;
begin
  foreach f in array array[
    'public.nc_verify_cron(text)',
    'public.nc_ai_read(int,int)',
    'public.nc_ai_ack(bigint)',
    'public.nc_ai_fail(bigint,int)',
    'public.nc_ai_context(int)',
    'public.nc_ai_insert(int,text,jsonb)',
    'public.nc_ai_log(text,text,text,text,int,int,boolean,text)',
    'public.nc_publish_pending()',
    'public.nc_publish_items(text,boolean)',
    'public.nc_publish_commit(text,int,text,int,text,text,int,uuid[])',
    'public.nc_publish_manifest(text)'] loop
    execute format('revoke execute on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;

-- ---------- public bucket for published bundles ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('content', 'content', true, 5242880,
        array['application/json'])
on conflict (id) do nothing;
