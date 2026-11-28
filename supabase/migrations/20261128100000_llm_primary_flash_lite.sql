-- gemini-3.8-flash returns 503 (high demand) most of the time on the free tier:
-- use flash-lite first, keep 3.8 as fallback. Idempotent.
update core.settings set value = value
  || jsonb_build_object('primary',  jsonb_build_object('provider','gemini','model','gemini-3.5-flash-lite'))
  || jsonb_build_object('fallback', jsonb_build_object('provider','gemini','model','gemini-3.8-flash')),
  updated_at = now()
where key = 'llm';

-- Privacy promise in the apps: original question text is deleted after 12 months
-- (the edited, shared answer stays). Runs with the weekly housekeeping.
select cron.schedule('questions-retention', '30 20 * * 0', $$
  delete from content.questions where created_at < now() - interval '12 months';
  delete from core.gateway_usage where day < (now() - interval '60 days')::date;
$$);
