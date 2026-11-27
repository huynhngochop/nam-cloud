-- =============================================================
-- nam-core · vault secrets used by pg_cron → Edge Functions.
-- Idempotent. cron_secret is random per database and never leaves it
-- (Edge Functions verify it through nc_verify_cron()).
-- project_url: this repo targets one project; local/CI DBs get the
-- same value, which is harmless because local cron calls just fail.
-- =============================================================
do $$
begin
  if not exists (select 1 from vault.secrets where name = 'project_url') then
    perform vault.create_secret('https://zmyniorgbzpconhyxhtu.supabase.co',
                                'project_url', 'Project API URL (nam-core)');
  end if;
  if not exists (select 1 from vault.secrets where name = 'cron_secret') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'),
                                'cron_secret', 'Shared secret: pg_cron → Edge Functions');
  end if;
end $$;
