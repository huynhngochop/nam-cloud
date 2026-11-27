-- =============================================================
-- nam-core · 0007 keep-alive ping + health view
-- GitHub Actions calls nc_ping daily so the free project never
-- reaches 7 days without a database request.
-- =============================================================

create table core.heartbeat (
  id   int primary key default 1 check (id = 1),
  at   timestamptz not null default now(),
  src  text
);
alter table core.heartbeat enable row level security;
insert into core.heartbeat (id, src) values (1, 'init');

create or replace function public.nc_ping(p_src text default 'client') returns jsonb
language sql security definer set search_path = '' as $$
  update core.heartbeat set at = now(), src = left(p_src, 40) where id = 1
  returning jsonb_build_object('ok', true, 'at', at)
$$;
grant execute on function public.nc_ping(text) to anon, authenticated;

-- One-glance status for the owner (service_role / SQL editor).
create or replace function public.nc_health() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'heartbeat',      (select at from core.heartbeat where id = 1),
    'queue_ai_jobs',  (select queue_length from pgmq.metrics('ai_jobs')),
    'items',          (select jsonb_object_agg(status, n) from
                        (select status, count(*) n from content.items group by status) s),
    'ai_calls_24h',   (select jsonb_build_object('ok', count(*) filter (where ok),
                                                 'fail', count(*) filter (where not ok))
                       from core.ai_usage where at > now() - interval '24 hours'),
    'last_errors',    (select coalesce(jsonb_agg(e), '[]') from (
                        select at, model, error from core.ai_usage
                        where not ok order by at desc limit 5) e),
    'cron_failures_24h', (select count(*) from cron.job_run_details
                          where status = 'failed' and start_time > now() - interval '24 hours'),
    'db_size_mb',     (select round(pg_database_size(current_database()) / 1048576.0, 1)))
$$;
revoke execute on function public.nc_health() from public, anon, authenticated;
grant execute on function public.nc_health() to service_role;
