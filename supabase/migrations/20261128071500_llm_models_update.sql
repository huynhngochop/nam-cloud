-- gemini-2.5-flash is no longer available to new API users (404).
-- Primary: gemini-3.8-flash, fallback: gemini-3.5-flash-lite. Idempotent.
update core.settings
set value = value
  || jsonb_build_object('primary',  jsonb_build_object('provider','gemini','model','gemini-3.8-flash'))
  || jsonb_build_object('fallback', jsonb_build_object('provider','gemini','model','gemini-3.5-flash-lite'))
  || jsonb_build_object('max_jobs_per_run', 1),
    updated_at = now()
where key = 'llm';
