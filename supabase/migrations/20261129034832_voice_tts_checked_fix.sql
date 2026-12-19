-- Migration đã áp thẳng vào database production ngày 29/11/2026 (ngoài repo).
-- Chép nguyên văn từ supabase_migrations.schema_migrations để lịch sử repo khớp database.

create or replace function public.nc_voice_checked(p_id text, p_score real, p_heard text, p_path text,
                                                   p_retry_at timestamptz default null)
returns text language plpgsql security definer set search_path = '' as $$
declare j voice.jobs; v_min real; v_max int; v_keep_best boolean; v_status text;
begin
  select * into j from voice.jobs where id = p_id for update;
  if not found or j.status <> 'check' then return 'skip'; end if;
  if p_score is null then
    update voice.jobs set next_at = coalesce(p_retry_at, now() + interval '5 minutes'), updated_at = now() where id = p_id;
    return 'later';
  end if;
  select coalesce((value->>'check_min')::real, 0.85), coalesce((value->>'max_tries')::int, 6)
    into v_min, v_max from voice.state where key = 'config';
  v_status := case when p_score >= v_min or j.tries >= v_max then 'done' else 'pending' end;
  -- Hết số lần mà lần này kém hơn lần trước: giữ tệp của lần khớp nhất.
  v_keep_best := v_status = 'done' and j.best_path is not null and p_score < coalesce(j.best_score, -1);
  update voice.jobs set
     status = v_status,
     score = case when v_keep_best then j.best_score else p_score end,
     heard = left(p_heard, 2000),
     best_score = greatest(coalesce(j.best_score, -1), p_score),
     best_path = case when p_score >= coalesce(j.best_score, -1) then p_path else j.best_path end,
     audio_path = case when v_keep_best then j.best_path else p_path end,
     error = case when v_status = 'pending' then format('lệch chữ: %s', round(p_score::numeric, 2)) end,
     next_at = now(), updated_at = now()
   where id = p_id;
  return v_status;
end $$;
revoke all on function public.nc_voice_checked(text, real, text, text, timestamptz) from public, anon, authenticated;
grant execute on function public.nc_voice_checked(text, real, text, text, timestamptz) to service_role;
