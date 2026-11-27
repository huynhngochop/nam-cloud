-- One-time, idempotent. NOT a migration (contains environment-specific values).
-- Run in the SQL editor of the target project, or:
--   psql "$SUPABASE_DB_URL" -v project_url="https://<ref>.supabase.co" -f supabase/bootstrap.sql
-- Creates vault secrets used by pg_cron → Edge Functions.

\if :{?project_url}
\else
  \echo 'Pass -v project_url=https://<ref>.supabase.co'
  \quit
\endif

select set_config('nc.project_url', :'project_url', false);

do $$
begin
  if not exists (select 1 from vault.secrets where name = 'project_url') then
    perform vault.create_secret(current_setting('nc.project_url'), 'project_url', 'Project API URL');
  end if;
  if not exists (select 1 from vault.secrets where name = 'cron_secret') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'),
                                'cron_secret', 'Shared secret: pg_cron → Edge Functions');
  end if;
end $$;

-- Make yourself admin (content review) — replace with your auth user id:
-- insert into core.admins (user_id) values ('00000000-0000-0000-0000-000000000000');
