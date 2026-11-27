begin;
create extension if not exists pgtap with schema extensions;
select plan(12);

-- two users
insert into auth.users (id, email) values
  ('11111111-1111-1111-1111-111111111111', 'a@test.local'),
  ('22222222-2222-2222-2222-222222222222', 'b@test.local');

-- A creates a family group in thanhtam
reset role; select set_config('request.jwt.claims', '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}', true); set local role authenticated;
select lives_ok($$ select public.nc_create_group('thanhtam', 'family', 'Nhà A') $$, 'create group');
reset role;
create temp table g as select id from core.groups where name = 'Nhà A';
grant select on g to authenticated;

-- direct table access is blocked
reset role; select set_config('request.jwt.claims', '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}', true); set local role authenticated;
select throws_ok($$ select * from core.groups $$, '42501', null, 'tables not reachable directly');

-- sync needs a paid plan
select throws_ok(format($$ select public.nc_sync_push(%L, gen_random_uuid(), '[]', '[]') $$, (select id from g)),
  'P0001', 'plan_required', 'push blocked without plan');
reset role;
select public.nc_grant_entitlement('11111111-1111-1111-1111-111111111111', 'thanhtam', 'pro', now() + interval '1 year');

-- push one record
reset role; select set_config('request.jwt.claims', '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}', true); set local role authenticated;
select is((public.nc_sync_push((select id from g), 'aaaaaaaa-0000-0000-0000-000000000001',
  '[{"collection":"so_gio","id":"bbbbbbbb-0000-0000-0000-000000000001","data":{"ten":"Ông nội"},"updated_at":"2026-01-01T00:00:00Z"}]',
  '[]') ->> 'applied')::int, 1, 'record applied');

-- older write loses (LWW)
select is((public.nc_sync_push((select id from g), 'aaaaaaaa-0000-0000-0000-000000000002',
  '[{"collection":"so_gio","id":"bbbbbbbb-0000-0000-0000-000000000001","data":{"ten":"cũ"},"updated_at":"2025-01-01T00:00:00Z"}]',
  '[]') ->> 'applied')::int, 0, 'stale write rejected');

-- events are idempotent
select is((public.nc_sync_push((select id from g), 'aaaaaaaa-0000-0000-0000-000000000001', '[]',
  '[{"id":"cccccccc-0000-0000-0000-000000000001","collection":"stock","payload":{"d":-2},"occurred_at":"2026-01-01T00:00:00Z"}]')
  ->> 'events')::int, 1, 'event inserted');
select is((public.nc_sync_push((select id from g), 'aaaaaaaa-0000-0000-0000-000000000001', '[]',
  '[{"id":"cccccccc-0000-0000-0000-000000000001","collection":"stock","payload":{"d":-2},"occurred_at":"2026-01-01T00:00:00Z"}]')
  ->> 'events')::int, 0, 'duplicate event ignored');

-- pull returns both
select is(jsonb_array_length(public.nc_sync_pull((select id from g), 0) -> 'changes'), 2, 'pull returns record + event');
select is(public.nc_sync_pull((select id from g), 0) -> 'changes' -> 0 -> 'data' ->> 'ten', 'Ông nội', 'winner kept');

-- invite B
create temp table inv as select public.nc_create_invite((select id from g)) ->> 'code' as code;

-- B (not member) cannot pull
reset role; select set_config('request.jwt.claims', '{"sub":"22222222-2222-2222-2222-222222222222","role":"authenticated"}', true); set local role authenticated;
select throws_ok(format($$ select public.nc_sync_pull(%L, 0) $$, (select id from g)), '42501', null, 'non-member blocked');
select lives_ok(format($$ select public.nc_join_group(%L) $$, (select code from inv)), 'join with code');
select is(jsonb_array_length(public.nc_sync_pull((select id from g), 0) -> 'changes'), 2, 'member can pull after join');

reset role;
select * from finish();
rollback;
