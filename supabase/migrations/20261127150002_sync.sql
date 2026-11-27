-- =============================================================
-- nam-core · 0003 generic offline-first sync
--
-- records : document store, last-write-wins per record
--           (client_updated_at, then device_id as tie-break)
-- events  : append-only, idempotent (id from client) — for values
--           that must add up across devices: stock deltas, payments.
-- seq     : server-assigned monotonic cursor → no clock-skew bugs.
-- Realtime: a tiny "poke" broadcast on topic sync:<group> after each
--           push; devices then call nc_sync_pull. No row data on the wire.
-- =============================================================

create sequence sync.change_seq;

create table sync.records (
  group_id          uuid   not null references core.groups(id) on delete cascade,
  collection        text   not null check (collection ~ '^[a-z][a-z0-9_]{0,40}$'),
  id                uuid   not null,
  data              jsonb,
  deleted           boolean not null default false,
  client_updated_at timestamptz not null,
  device_id         uuid   not null,
  updated_by        uuid   not null,
  seq               bigint not null default nextval('sync.change_seq'),
  server_updated_at timestamptz not null default now(),
  primary key (group_id, collection, id),
  constraint record_size check (pg_column_size(data) <= 65536)
);
create index records_pull_idx on sync.records (group_id, seq);

create table sync.events (
  id          uuid   primary key,                -- client UUIDv7 = idempotency key
  group_id    uuid   not null references core.groups(id) on delete cascade,
  collection  text   not null check (collection ~ '^[a-z][a-z0-9_]{0,40}$'),
  entity_id   uuid,
  payload     jsonb  not null,
  occurred_at timestamptz not null,
  device_id   uuid   not null,
  created_by  uuid   not null,
  seq         bigint not null default nextval('sync.change_seq'),
  constraint event_size check (pg_column_size(payload) <= 16384)
);
create index events_pull_idx on sync.events (group_id, seq);

alter table sync.records enable row level security;
alter table sync.events  enable row level security;

-- ---------- push ----------
-- p_records: [{collection,id,data,deleted,updated_at}]
-- p_events : [{id,collection,entity_id,payload,occurred_at}]
create or replace function public.nc_sync_push(
  p_group uuid, p_device uuid,
  p_records jsonb default '[]'::jsonb,
  p_events  jsonb default '[]'::jsonb)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := private.require_uid();
  v_max int  := coalesce((private.setting('sync') ->> 'max_batch')::int, 500);
  v_rec_in int := jsonb_array_length(coalesce(p_records, '[]'));
  v_evt_in int := jsonb_array_length(coalesce(p_events,  '[]'));
  v_applied int := 0; v_events int := 0; v_stale jsonb;
begin
  if not private.is_group_member(p_group) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not private.group_can_sync(p_group) then
    raise exception 'plan_required';
  end if;
  if v_rec_in + v_evt_in > v_max then
    raise exception 'batch_too_large' using detail = v_max::text;
  end if;

  with incoming as (
    select r.collection, r.id, r.data, coalesce(r.deleted, false) as deleted,
           r.updated_at
    from jsonb_to_recordset(coalesce(p_records, '[]'))
      as r(collection text, id uuid, data jsonb, deleted boolean, updated_at timestamptz)
  ), up as (
    insert into sync.records as t
      (group_id, collection, id, data, deleted, client_updated_at, device_id, updated_by)
    select p_group, collection, id, case when deleted then null else data end,
           deleted, least(updated_at, now() + interval '5 minutes'), p_device, v_uid
    from incoming
    on conflict (group_id, collection, id) do update
      set data = excluded.data, deleted = excluded.deleted,
          client_updated_at = excluded.client_updated_at,
          device_id = excluded.device_id, updated_by = excluded.updated_by,
          seq = nextval('sync.change_seq'), server_updated_at = now()
      where (excluded.client_updated_at, excluded.device_id)
          > (t.client_updated_at, t.device_id)
    returning t.collection, t.id
  )
  select count(*) into v_applied from up;

  -- records that lost LWW: send the winning server copy back
  select coalesce(jsonb_agg(jsonb_build_object(
           'collection', s.collection, 'id', s.id, 'data', s.data,
           'deleted', s.deleted, 'updated_at', s.client_updated_at, 'seq', s.seq)), '[]')
  into v_stale
  from jsonb_to_recordset(coalesce(p_records, '[]'))
         as r(collection text, id uuid, updated_at timestamptz)
  join sync.records s on s.group_id = p_group and s.collection = r.collection and s.id = r.id
  where s.device_id <> p_device or s.client_updated_at <> r.updated_at;

  with ins as (
    insert into sync.events (id, group_id, collection, entity_id, payload, occurred_at,
                             device_id, created_by)
    select e.id, p_group, e.collection, e.entity_id, e.payload,
           least(e.occurred_at, now() + interval '5 minutes'), p_device, v_uid
    from jsonb_to_recordset(coalesce(p_events, '[]'))
      as e(id uuid, collection text, entity_id uuid, payload jsonb, occurred_at timestamptz)
    on conflict (id) do nothing
    returning 1
  )
  select count(*) into v_events from ins;

  if v_applied + v_events > 0 then
    perform realtime.send(
      jsonb_build_object('device', p_device, 'n', v_applied + v_events),
      'changed', 'sync:' || p_group::text, true);
  end if;

  -- No cursor here on purpose: the client must still pull to see other devices' changes.
  return jsonb_build_object(
    'applied', v_applied, 'events', v_events, 'conflicts', v_stale);
end $$;

-- ---------- pull ----------
create or replace function public.nc_sync_pull(
  p_group uuid, p_cursor bigint default 0, p_limit int default 500)
returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare
  v_lim int := least(greatest(coalesce(p_limit, 500), 1), 1000);
  v_rows jsonb; v_max bigint; v_n int;
begin
  perform private.require_uid();
  if not private.is_group_member(p_group) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if not private.group_can_sync(p_group) then
    raise exception 'plan_required';
  end if;

  with changes as (
    select 'r' as k, seq, jsonb_build_object(
             'collection', collection, 'id', id, 'data', data, 'deleted', deleted,
             'updated_at', client_updated_at, 'device', device_id) as body
    from sync.records where group_id = p_group and seq > p_cursor
    union all
    select 'e', seq, jsonb_build_object(
             'id', id, 'collection', collection, 'entity_id', entity_id,
             'payload', payload, 'occurred_at', occurred_at, 'device', device_id)
    from sync.events where group_id = p_group and seq > p_cursor
    order by seq
    limit v_lim
  )
  select coalesce(jsonb_agg(body || jsonb_build_object('kind', k, 'seq', seq) order by seq), '[]'),
         max(seq), count(*)
  into v_rows, v_max, v_n
  from changes;

  return jsonb_build_object(
    'changes', v_rows,
    'cursor', coalesce(v_max, p_cursor),
    'has_more', v_n = v_lim);
end $$;

grant execute on function public.nc_sync_push(uuid, uuid, jsonb, jsonb) to authenticated;
grant execute on function public.nc_sync_pull(uuid, bigint, int)       to authenticated;

-- ---------- Realtime authorization: only members hear their group's poke ----------
grant usage on schema private to authenticated;
grant execute on function private.uid() to authenticated;
grant execute on function private.is_group_member(uuid) to authenticated;

create policy "members receive sync pokes"
on realtime.messages for select to authenticated
using (
  realtime.topic() like 'sync:%'
  and private.is_group_member(nullif(split_part(realtime.topic(), ':', 2), '')::uuid)
);

-- ---------- housekeeping: purge very old tombstones ----------
create or replace function private.purge_tombstones() returns int
language sql security definer set search_path = '' as $$
  with d as (
    delete from sync.records
    where deleted and server_updated_at < now()
      - make_interval(days => coalesce((private.setting('sync') ->> 'tombstone_days')::int, 180))
    returning 1)
  select count(*)::int from d
$$;
