-- =============================================================
-- nam-core · 0002 groups (family / shop / personal), members,
-- entitlements (paid plans), devices.
-- =============================================================

create table core.groups (
  id           uuid primary key default gen_random_uuid(),
  app_id       text not null references core.apps(id),
  kind         text not null check (kind in ('personal','family','shop')),
  name         text not null check (char_length(name) between 1 and 80),
  owner_id     uuid not null references auth.users(id) on delete cascade,
  invite_code  text unique,
  invite_expires_at timestamptz,
  created_at   timestamptz not null default now()
);
create index on core.groups (owner_id);

create table core.group_members (
  group_id  uuid not null references core.groups(id) on delete cascade,
  user_id   uuid not null references auth.users(id) on delete cascade,
  role      text not null default 'member' check (role in ('owner','admin','member')),
  joined_at timestamptz not null default now(),
  primary key (group_id, user_id)
);
create index on core.group_members (user_id);

create table core.entitlements (
  user_id    uuid not null references auth.users(id) on delete cascade,
  app_id     text not null references core.apps(id),
  plan       text not null check (plan in ('free','pro','premium')),
  expires_at timestamptz,                      -- null = no expiry
  source     text not null default 'manual',   -- google_play | app_store | code | manual
  source_ref text,                             -- purchase token / order id
  updated_at timestamptz not null default now(),
  primary key (user_id, app_id)
);

create table core.devices (
  id           uuid primary key,               -- generated on the device
  user_id      uuid not null references auth.users(id) on delete cascade,
  app_id       text not null references core.apps(id),
  platform     text check (platform in ('android','ios','web')),
  app_version  text,
  last_seen_at timestamptz not null default now()
);
create index on core.devices (user_id);

alter table core.groups        enable row level security;
alter table core.group_members enable row level security;
alter table core.entitlements  enable row level security;
alter table core.devices       enable row level security;

-- ---------- membership helpers ----------
create or replace function private.is_group_member(p_group uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from core.group_members
    where group_id = p_group and user_id = private.uid())
$$;

create or replace function private.group_role(p_group uuid) returns text
language sql stable security definer set search_path = '' as $$
  select role from core.group_members
  where group_id = p_group and user_id = private.uid()
$$;

-- Sync is allowed when the group's OWNER holds a plan listed in apps.sync_plans
-- (owner pays → whole family/shop syncs).
create or replace function private.group_can_sync(p_group uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((
    select cardinality(a.sync_plans) = 0
        or exists (
          select 1 from core.entitlements e
          where e.user_id = g.owner_id and e.app_id = g.app_id
            and e.plan = any (a.sync_plans)
            and (e.expires_at is null or e.expires_at > now()))
    from core.groups g join core.apps a on a.id = g.app_id
    where g.id = p_group), false)
$$;

create or replace function private.new_invite_code() returns text
language sql volatile set search_path = '' as $$
  -- 8 chars, no ambiguous 0/O/1/I
  select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789',
                           1 + (get_byte(extensions.gen_random_bytes(1), 0) % 32), 1), '')
  from generate_series(1, 8)
$$;

-- =============================================================
-- Public RPCs (called by apps through supabase-js .rpc())
-- =============================================================

-- Register / refresh this device. Returns my groups + entitlements for the app.
create or replace function public.nc_hello(
  p_app text, p_device uuid, p_platform text default null, p_app_version text default null)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := private.require_uid();
begin
  if not exists (select 1 from core.apps where id = p_app) then
    raise exception 'unknown_app';
  end if;
  insert into core.devices (id, user_id, app_id, platform, app_version, last_seen_at)
  values (p_device, v_uid, p_app, p_platform, p_app_version, now())
  on conflict (id) do update
    set last_seen_at = now(), app_version = excluded.app_version,
        platform = excluded.platform
    where core.devices.user_id = v_uid;

  return jsonb_build_object(
    'user_id', v_uid,
    'entitlement', (select to_jsonb(e) - 'user_id' - 'source_ref'
                    from core.entitlements e
                    where e.user_id = v_uid and e.app_id = p_app),
    'groups', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', g.id, 'kind', g.kind, 'name', g.name, 'role', m.role,
               'can_sync', private.group_can_sync(g.id),
               'members', (select count(*) from core.group_members x where x.group_id = g.id))
             order by g.created_at)
      from core.group_members m join core.groups g on g.id = m.group_id
      where m.user_id = v_uid and g.app_id = p_app), '[]'::jsonb));
end $$;

create or replace function public.nc_create_group(p_app text, p_kind text, p_name text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := private.require_uid(); v_id uuid; v_count int;
begin
  select count(*) into v_count from core.groups where owner_id = v_uid and app_id = p_app;
  if v_count >= 5 then raise exception 'too_many_groups'; end if;

  insert into core.groups (app_id, kind, name, owner_id)
  values (p_app, p_kind, p_name, v_uid) returning id into v_id;
  insert into core.group_members (group_id, user_id, role) values (v_id, v_uid, 'owner');
  return jsonb_build_object('id', v_id, 'kind', p_kind, 'name', p_name, 'role', 'owner');
end $$;

-- Owner/admin creates a fresh invite code valid 7 days.
create or replace function public.nc_create_invite(p_group uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_code text;
begin
  perform private.require_uid();
  if coalesce(private.group_role(p_group), '') not in ('owner','admin') then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  loop
    v_code := private.new_invite_code();
    exit when not exists (select 1 from core.groups where invite_code = v_code);
  end loop;
  update core.groups set invite_code = v_code, invite_expires_at = now() + interval '7 days'
  where id = p_group;
  return jsonb_build_object('code', v_code, 'expires_at', now() + interval '7 days');
end $$;

create or replace function public.nc_join_group(p_code text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := private.require_uid(); g core.groups; v_max int; v_n int;
begin
  select * into g from core.groups
  where invite_code = upper(trim(p_code)) and invite_expires_at > now();
  if g.id is null then raise exception 'invalid_code'; end if;

  select max_group_members into v_max from core.apps where id = g.app_id;
  select count(*) into v_n from core.group_members where group_id = g.id;
  if v_n >= v_max then raise exception 'group_full'; end if;

  insert into core.group_members (group_id, user_id, role)
  values (g.id, v_uid, 'member') on conflict do nothing;
  return jsonb_build_object('id', g.id, 'kind', g.kind, 'name', g.name, 'role',
                            private.group_role(g.id));
end $$;

create or replace function public.nc_leave_group(p_group uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := private.require_uid();
begin
  if private.group_role(p_group) = 'owner' then
    raise exception 'owner_cannot_leave';  -- transfer or delete instead
  end if;
  delete from core.group_members where group_id = p_group and user_id = v_uid;
end $$;

create or replace function public.nc_remove_member(p_group uuid, p_user uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  perform private.require_uid();
  if coalesce(private.group_role(p_group), '') not in ('owner','admin') then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  delete from core.group_members
  where group_id = p_group and user_id = p_user and role <> 'owner';
end $$;

-- Server-only: grant a plan (called by billing webhook / admin).
create or replace function public.nc_grant_entitlement(
  p_user uuid, p_app text, p_plan text, p_expires timestamptz,
  p_source text default 'manual', p_ref text default null) returns void
language sql security definer set search_path = '' as $$
  insert into core.entitlements (user_id, app_id, plan, expires_at, source, source_ref, updated_at)
  values (p_user, p_app, p_plan, p_expires, p_source, p_ref, now())
  on conflict (user_id, app_id) do update
    set plan = excluded.plan, expires_at = excluded.expires_at,
        source = excluded.source, source_ref = excluded.source_ref, updated_at = now()
$$;

grant execute on function
  public.nc_hello(text, uuid, text, text),
  public.nc_create_group(text, text, text),
  public.nc_create_invite(uuid),
  public.nc_join_group(text),
  public.nc_leave_group(uuid),
  public.nc_remove_member(uuid, uuid)
to authenticated;

revoke execute on function public.nc_grant_entitlement(uuid, text, text, timestamptz, text, text)
  from public, anon, authenticated;
grant execute on function public.nc_grant_entitlement(uuid, text, text, timestamptz, text, text)
  to service_role;
