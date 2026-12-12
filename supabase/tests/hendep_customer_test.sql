begin;
create extension if not exists pgtap with schema extensions;
select plan(13);

-- Chủ tiệm A tạo tiệm, bật trang đặt lịch
insert into auth.users (id, email) values
  ('31111111-1111-1111-1111-111111111111', 'owner@test.local'),
  ('32222222-2222-2222-2222-222222222222', 'other@test.local');
reset role; select set_config('request.jwt.claims', '{"sub":"31111111-1111-1111-1111-111111111111","role":"authenticated"}', true); set local role authenticated;
select lives_ok($$ select public.nc_create_group('hendep', 'shop', 'Tiệm A') $$, 'create shop group');
reset role;
create temp table g as select id from core.groups where name = 'Tiệm A';
grant select on g to authenticated, anon;
insert into core.booking_pages (slug, group_id) select 'tiem-a', id from g;

insert into sync.records (group_id, collection, id, data, client_updated_at, device_id, updated_by)
select g.id, r.collection, r.id::uuid, r.data::jsonb, now(), gen_random_uuid(), '31111111-1111-1111-1111-111111111111'
from g, (values
  ('shop', '41111111-0000-0000-0000-000000000001',
   '{"name":"Tiệm A","settings":{"selfBooking":true,"minLeadMin":60,"cancelBeforeH":2,"stampGoal":5,"depositForNoShow":true,"bank":{"bin":"970436","account":"0123456789","holder":"NGUYEN A"}}}'),
  ('service', '42222222-0000-0000-0000-000000000001', '{"id":"42222222-0000-0000-0000-000000000001","name":"Cắt","durationMin":30,"price":100000,"cycleDays":35}'),
  ('staff', '43333333-0000-0000-0000-000000000001', '{"id":"43333333-0000-0000-0000-000000000001","name":"Lan","role":"stylist"}'),
  ('customer', '44444444-0000-0000-0000-000000000001', '{"id":"44444444-0000-0000-0000-000000000001","name":"Trần Thị Mai","phone":"0912345678"}'),
  ('customer', '44444444-0000-0000-0000-000000000002', '{"id":"44444444-0000-0000-0000-000000000002","name":"Lê Văn Nam","phone":"0987654321"}')
) as r(collection, id, data);

insert into sync.records (group_id, collection, id, data, client_updated_at, device_id, updated_by)
select g.id, 'booking', b.id::uuid,
       jsonb_build_object('id', b.id, 'customerId', b.cust, 'staffId', '43333333-0000-0000-0000-000000000001',
                          'serviceIds', jsonb_build_array('42222222-0000-0000-0000-000000000001'), 'status', b.status,
                          'startAt', (extract(epoch from now() + b.off) * 1000)::bigint,
                          'endAt', (extract(epoch from now() + b.off + interval '30 minutes') * 1000)::bigint),
       now(), gen_random_uuid(), '31111111-1111-1111-1111-111111111111'
from g, (values
  ('45555555-0000-0000-0000-000000000001', '44444444-0000-0000-0000-000000000001', 'completed', interval '-5 days'),
  ('45555555-0000-0000-0000-000000000002', '44444444-0000-0000-0000-000000000001', 'confirmed', interval '10 days'),
  ('45555555-0000-0000-0000-000000000003', '44444444-0000-0000-0000-000000000002', 'confirmed', interval '6 days')
) as b(id, cust, status, off);

-- Tiệm cấp link cho khách Mai (cùng số viết khác nhau → cùng link)
reset role; select set_config('request.jwt.claims', '{"sub":"31111111-1111-1111-1111-111111111111","role":"authenticated"}', true); set local role authenticated;
create temp table tk as select public.nc_hd_token((select id from g), '0912 345 678') as t;
select is(public.nc_hd_token((select id from g), '+84912345678'), (select t from tk), 'same phone gets the same link');

-- Người ngoài tiệm không cấp được link
reset role; select set_config('request.jwt.claims', '{"sub":"32222222-2222-2222-2222-222222222222","role":"authenticated"}', true); set local role authenticated;
select throws_ok(format($$ select public.nc_hd_token(%L, '0912345678') $$, (select id from g)), '42501', null, 'non-member cannot issue links');

-- Khách (ẩn danh) xem lịch của mình, không thấy lịch khách khác
reset role;
grant select on tk to anon;
set local role anon;
select is((public.nc_hd_me('tiem-a', (select t->>'token' from tk)) ->> 'visits')::int, 1, 'me: visits counted');
select is(jsonb_array_length(public.nc_hd_me('tiem-a', (select t->>'token' from tk)) -> 'bookings'), 2, 'me: only own bookings');
select throws_ok($$ select public.nc_hd_me('tiem-a', 'sai-token') $$, 'P0001', 'bad_link', 'wrong token rejected');

-- Không đổi lịch của người khác, đánh giá đúng một lần
select throws_ok(format($$ select public.nc_hd_change('tiem-a', %L, '45555555-0000-0000-0000-000000000003', 'cancel') $$,
  (select t->>'token' from tk)), 'P0001', 'not_found', 'cannot touch another customer''s booking');
select lives_ok(format($$ select public.nc_hd_change('tiem-a', %L, '45555555-0000-0000-0000-000000000002', 'cancel') $$,
  (select t->>'token' from tk)), 'cancel own booking');
select lives_ok(format($$ select public.nc_hd_review('tiem-a', %L, '45555555-0000-0000-0000-000000000001', 5, 'Tốt') $$,
  (select t->>'token' from tk)), 'review completed booking');
select throws_ok(format($$ select public.nc_hd_review('tiem-a', %L, '45555555-0000-0000-0000-000000000001', 4, 'lần 2') $$,
  (select t->>'token' from tk)), 'P0001', 'already', 'one review per booking');
select is((public.nc_hd_shop('tiem-a') -> 'extras' -> 'reviews' ->> 'count')::int, 1, 'shop page shows the review');

-- Đặt lịch: mã giới thiệu + đi cùng bạn tạo 1 + 2 yêu cầu
select lives_ok(format($$ select public.nc_booking_request('tiem-a', jsonb_build_object(
  'name', 'Hoa', 'phone', '0909123456', 'serviceIds', jsonb_build_array('42222222-0000-0000-0000-000000000001'),
  'startAt', (extract(epoch from now() + interval '3 days') * 1000)::bigint,
  'ref', %L, 'party', jsonb_build_array('Cúc', 'Đào'))) $$, (select t->>'ref' from tk)), 'request with referral and party');
reset role;
select is((select count(*)::int from sync.events where collection = 'web_booking'
           and payload->>'phone' = '0909123456'), 3, 'party creates one request per person');

select * from finish();
rollback;
