-- =============================================================
-- nam-core · 0006 schedules (times in UTC; VN = UTC+7)
-- Requires vault secrets 'project_url' and 'cron_secret'
-- (created by supabase/bootstrap.sql, never committed).
-- =============================================================

-- 02:00 VN — plan today's AI jobs
select cron.schedule('ai-plan-daily', '0 19 * * *',
  $$ select private.enqueue_ai_jobs() $$);

-- every 2 min — run the worker ONLY if the queue has messages
select cron.schedule('ai-worker', '*/2 * * * *',
  $$ select private.kick('ai-enrich', 'ai_jobs') $$);

-- 04:00 VN — publish approved content as bundles
select cron.schedule('content-publish', '0 21 * * *',
  $$ select private.kick('content-publish') $$);

-- Sunday 03:00 VN — housekeeping
select cron.schedule('housekeeping', '0 20 * * 0', $$
  select private.purge_tombstones();
  delete from net._http_response where created < now() - interval '2 days';
  delete from cron.job_run_details where end_time < now() - interval '14 days';
  delete from core.ai_usage where at < now() - interval '120 days';
$$);
