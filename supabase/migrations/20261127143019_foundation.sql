-- =============================================================
-- nam-core · 0001 foundation
-- Extensions, schemas, apps registry, settings, helper functions
-- Tables live in non-exposed schemas (core/sync/content/private).
-- Clients only reach data through RPC functions in `public`.
-- =============================================================

create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;
create extension if not exists pgmq;
create extension if not exists vector with schema extensions;
create extension if not exists pg_trgm with schema extensions;
create extension if not exists unaccent with schema extensions;

create schema if not exists core;
create schema if not exists sync;
create schema if not exists content;
create schema if not exists private;

-- No direct access for client roles; RPCs (security definer) mediate.
revoke all on schema core, sync, content, private from public, anon, authenticated;
grant usage on schema core, sync, content, private to service_role;
alter default privileges in schema core, sync, content, private
  grant all on tables to service_role;
alter default privileges in schema core, sync, content, private
  grant all on sequences to service_role;
-- Functions are not executable by everyone unless granted explicitly.
alter default privileges revoke execute on functions from public;
alter default privileges in schema public revoke execute on functions from anon, authenticated;

-- ---------- apps registry ----------
create table core.apps (
  id               text primary key check (id ~ '^[a-z][a-z0-9_]{1,30}$'),
  name             text not null,
  -- plans that unlock cloud sync; empty array = sync free for everyone
  sync_plans       text[] not null default '{pro,premium}',
  max_group_members int  not null default 10,
  created_at       timestamptz not null default now()
);

insert into core.apps (id, name, sync_plans, max_group_members) values
  ('thanhtam', 'Thành Tâm', '{pro}',      12),
  ('meonha',   'Mẹo Nhà',   '{pro}',       5),
  ('quickpos', 'QuickPOS',  '{premium}',  20),
  ('nhip',     'Nhịp',      '{pro}',       5),
  ('hendep',   'Hẹn Đẹp',   '{pro}',      20),
  ('vigon',    'Ví Gọn',    '{pro}',       6);

-- ---------- key/value settings (models, limits) ----------
create table core.settings (
  key        text primary key,
  value      jsonb not null,
  updated_at timestamptz not null default now()
);

insert into core.settings (key, value) values
  ('llm', jsonb_build_object(
      'primary',  jsonb_build_object('provider','gemini','model','gemini-3.5-flash-lite'),
      'fallback', jsonb_build_object('provider','gemini','model','gemini-2.5-flash'),
      'groq',     jsonb_build_object('provider','groq','model','llama-3.3-70b-versatile'),
      'embedding',jsonb_build_object('provider','gemini','model','gemini-embedding-001','dims',768),
      'max_jobs_per_run', 3,
      'daily_item_budget', 120)),
  ('dedupe', jsonb_build_object('similarity_threshold', 0.90)),
  ('sync',   jsonb_build_object('max_batch', 500, 'tombstone_days', 180));

-- ---------- AI usage log ----------
create table core.ai_usage (
  id          bigint generated always as identity primary key,
  at          timestamptz not null default now(),
  app_id      text references core.apps(id),
  provider    text not null,
  model       text not null,
  purpose     text not null,            -- generate | embed
  tokens_in   int,
  tokens_out  int,
  ok          boolean not null,
  error       text
);
create index on core.ai_usage (at desc);

-- ---------- admins (can review content) ----------
create table core.admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  added_at timestamptz not null default now()
);

-- ---------- helpers ----------
create or replace function private.uid() returns uuid
language sql stable set search_path = '' as $$
  select nullif(current_setting('request.jwt.claims', true)::jsonb ->> 'sub', '')::uuid
$$;

create or replace function private.require_uid() returns uuid
language plpgsql stable set search_path = '' as $$
declare v uuid := private.uid();
begin
  if v is null then
    raise exception 'not_authenticated' using errcode = '28000';
  end if;
  return v;
end $$;

create or replace function private.is_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from core.admins where user_id = private.uid())
$$;

create or replace function private.setting(p_key text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select value from core.settings where key = p_key
$$;

alter table core.apps     enable row level security;
alter table core.settings enable row level security;
alter table core.ai_usage enable row level security;
alter table core.admins   enable row level security;
