-- =============================================================
-- Hẹn Đẹp · phía khách (cùng app, vai trò "khách")
--   - Link riêng của khách (token) do tiệm cấp khi gửi tin xác nhận:
--     xem lịch, đổi / hủy, tem, VIP, thẻ liệu trình, đánh giá.
--   - Trang tiệm mở rộng: đánh giá, ảnh, giới thiệu thợ, ưu đãi,
--     giờ vàng, mùa lễ, quà theo mốc.
--   - Đặt lịch: đặt sớm theo mùa lễ (tới 120 ngày), đi cùng bạn,
--     mã giới thiệu, cọc qua VietQR cho khách hay bỏ hẹn.
--   - Danh sách chờ.
-- Mọi thay đổi của khách là sync event ('hd_change', 'hd_review',
-- 'hd_waitlist', 'web_booking'); máy của tiệm kéo về và áp dụng.
-- Khách không đọc được tên / số điện thoại của khách khác.
-- =============================================================

create table core.hd_links (
  token        text primary key,
  group_id     uuid not null references core.groups(id) on delete cascade,
  phone9       text not null check (phone9 ~ '^[0-9]{9}$'),   -- 9 số cuối, khớp mọi cách viết (0…, +84…)
  ref_code     text not null check (ref_code ~ '^[A-Z2-9]{6}$'),
  created_at   timestamptz not null default now(),
  last_seen_at timestamptz,
  unique (group_id, phone9),
  unique (group_id, ref_code)
);
alter table core.hd_links enable row level security;

create or replace function private.hd_phone9(p text) returns text
language sql immutable set search_path = '' as $$
  select right(regexp_replace(coalesce(p, ''), '[^0-9]', '', 'g'), 9)
$$;

create or replace function private.hd_now_ms() returns bigint
language sql stable set search_path = '' as $$
  select (extract(epoch from now()) * 1000)::bigint
$$;

create or replace function private.hd_today() returns date
language sql stable set search_path = '' as $$
  select (now() at time zone 'Asia/Ho_Chi_Minh')::date
$$;

create or replace function private.hd_shop(p_group uuid) returns jsonb
language sql stable security definer set search_path = '' as $$
  select data from sync.records
  where group_id = p_group and collection = 'shop' and not deleted
  order by server_updated_at desc limit 1
$$;

-- Hồ sơ khách (bản ghi 'customer' của tiệm) trùng số điện thoại.
create or replace function private.hd_customer_ids(p_group uuid, p_phone9 text) returns text[]
language sql stable security definer set search_path = '' as $$
  select coalesce(array_agg(id::text), '{}') from sync.records
  where group_id = p_group and collection = 'customer' and not deleted
    and private.hd_phone9(data->>'phone') = p_phone9
$$;

-- Giờ bắt đầu xa nhất được đặt: 31 ngày, hoặc tới 120 ngày nếu rơi vào mùa lễ đang mở đặt sớm.
create or replace function private.hd_horizon_ok(p_shop jsonb, p_start bigint) returns boolean
language plpgsql stable set search_path = '' as $$
declare v_day date := (to_timestamp(p_start / 1000.0) at time zone 'Asia/Ho_Chi_Minh')::date;
        v_now bigint := private.hd_now_ms();
begin
  if p_start <= v_now + 31::bigint * 86400000 then return true; end if;
  if p_start > v_now + 120::bigint * 86400000 then return false; end if;
  return exists (
    select 1 from jsonb_array_elements(coalesce(p_shop->'settings'->'seasons', '[]'::jsonb)) s
    where coalesce((s->>'on')::boolean, true)
      and s->>'from' ~ '^\d{4}-\d{2}-\d{2}$' and s->>'to' ~ '^\d{4}-\d{2}-\d{2}$'
      and v_day between (s->>'from')::date and (s->>'to')::date
      and (s->>'opensAt' is null or s->>'opensAt' !~ '^\d{4}-\d{2}-\d{2}$'
           or (s->>'opensAt')::date <= private.hd_today()));
end $$;

create or replace function private.hd_new_ref() returns text
language sql volatile set search_path = '' as $$
  select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789',
                           1 + (get_byte(extensions.gen_random_bytes(1), 0) % 32), 1), '')
  from generate_series(1, 6)
$$;

-- ---------- Tiệm cấp link riêng cho khách (gửi kèm tin xác nhận) ----------
create or replace function public.nc_hd_token(p_group uuid, p_phone text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_p9 text := private.hd_phone9(p_phone); v_row core.hd_links; v_try int := 0;
begin
  perform private.require_uid();
  if not private.is_group_member(p_group) then raise exception 'forbidden' using errcode = '42501'; end if;
  if v_p9 !~ '^[35789][0-9]{8}$' then raise exception 'bad_phone'; end if;
  select * into v_row from core.hd_links where group_id = p_group and phone9 = v_p9;
  while v_row.token is null loop
    v_try := v_try + 1;
    if v_try > 5 then raise exception 'busy'; end if;
    begin
      insert into core.hd_links (token, group_id, phone9, ref_code)
      values (translate(encode(extensions.gen_random_bytes(18), 'base64'), '+/=', '-_'),
              p_group, v_p9, private.hd_new_ref())
      returning * into v_row;
    exception when unique_violation then
      select * into v_row from core.hd_links where group_id = p_group and phone9 = v_p9;
    end;
  end loop;
  return jsonb_build_object('token', v_row.token, 'ref', v_row.ref_code);
end $$;

-- Kiểm tra link của khách: đúng tiệm, đúng token.
create or replace function private.hd_link(p_slug text, p_token text) returns core.hd_links
language plpgsql security definer set search_path = '' as $$
declare v_g uuid := private.booking_group(p_slug); v_row core.hd_links;
begin
  if v_g is null then raise exception 'not_found'; end if;
  select * into v_row from core.hd_links where token = coalesce(p_token, '') and group_id = v_g;
  if v_row.token is null then raise exception 'bad_link'; end if;
  update core.hd_links set last_seen_at = now() where token = v_row.token
    and (last_seen_at is null or last_seen_at < now() - interval '1 hour');
  return v_row;
end $$;

-- ---------- Trang đặt lịch (giữ nguyên dữ liệu cũ, thêm tầm đặt 120 ngày cho mùa lễ) ----------
create or replace function public.nc_booking_page(p_slug text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_g uuid := private.booking_group(p_slug); v_shop jsonb;
begin
  if v_g is null then raise exception 'not_found'; end if;
  v_shop := private.hd_shop(v_g);
  if v_shop is null or coalesce((v_shop -> 'settings' ->> 'selfBooking')::boolean, false) = false then
    raise exception 'closed';
  end if;

  return jsonb_build_object(
    'shop', jsonb_build_object(
      'name', v_shop->>'name', 'type', v_shop->>'type', 'address', v_shop->>'address',
      'phone', v_shop->>'phone', 'hours', v_shop->'hours',
      'minLeadMin', coalesce((v_shop->'settings'->>'minLeadMin')::int, 60),
      'slotStepMin', coalesce((v_shop->'settings'->>'slotStepMin')::int, 15),
      'bufferMin', coalesce((v_shop->'settings'->>'bufferMin')::int, 0)),
    'services', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', data->>'id', 'name', data->>'name', 'group', data->>'group',
               'durationMin', (data->>'durationMin')::int, 'price', (data->>'price')::numeric,
               'staffIds', coalesce(data->'staffIds', '[]'::jsonb),
               'cycleDays', (data->>'cycleDays')::int)
             order by coalesce((data->>'order')::int, 0))
      from sync.records
      where group_id = v_g and collection = 'service' and not deleted
        and coalesce((data->>'visible')::boolean, true)), '[]'::jsonb),
    'staff', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', data->>'id', 'name', data->>'name',
               'shiftFrom', data->>'shiftFrom', 'shiftTo', data->>'shiftTo',
               'bio', left(data->>'bio', 200), 'photo', data->>'photo'))
      from sync.records
      where group_id = v_g and collection = 'staff' and not deleted
        and coalesce(data->>'role', 'stylist') in ('owner','manager','stylist')), '[]'::jsonb),
    'busy', coalesce((
      select jsonb_agg(jsonb_build_object(
               'staffId', data->>'staffId',
               'startAt', (data->>'startAt')::bigint, 'endAt', (data->>'endAt')::bigint))
      from sync.records
      where group_id = v_g and collection = 'booking' and not deleted
        and data->>'status' in ('confirmed','checked_in','in_service')
        and (data->>'endAt')::bigint > private.hd_now_ms()
        and (data->>'startAt')::bigint < private.hd_now_ms() + 120::bigint * 86400000), '[]'::jsonb)
      || coalesce((   -- requests not yet confirmed by the shop also block the slot
      select jsonb_agg(jsonb_build_object(
               'staffId', payload->>'staffId',
               'startAt', (payload->>'startAt')::bigint, 'endAt', (payload->>'endAt')::bigint))
      from sync.events
      where group_id = v_g and collection = 'web_booking'
        and occurred_at > now() - interval '2 days'
        and (payload->>'endAt')::bigint > private.hd_now_ms()), '[]'::jsonb));
end $$;

-- ---------- Thông tin thêm cho khách: đánh giá, ảnh, ưu đãi, tem, mùa lễ ----------
create or replace function public.nc_hd_shop(p_slug text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_g uuid := private.booking_group(p_slug); v_page jsonb; v_shop jsonb; v_set jsonb;
        v_hidden jsonb; v_golden jsonb;
begin
  v_page := public.nc_booking_page(p_slug);
  v_shop := private.hd_shop(v_g);
  v_set := coalesce(v_shop->'settings', '{}'::jsonb);
  v_hidden := coalesce(v_shop->'hiddenReviews', '[]'::jsonb);
  v_golden := case when v_set->'golden'->>'date' = private.hd_today()::text then v_set->'golden' end;

  return v_page || jsonb_build_object('extras', jsonb_build_object(
    'cancelBeforeH', coalesce((v_set->>'cancelBeforeH')::int, 2),
    'stampGoal',     coalesce((v_set->>'stampGoal')::int, 0),
    'stampReward',   left(v_set->>'stampReward', 80),
    'gifts',         coalesce(v_set->'gifts', '[]'::jsonb),
    'vipVisits',     coalesce((v_set->>'vipVisits')::int, 0),
    'vipSpend',      coalesce((v_set->>'vipSpend')::numeric, 0),
    'vipPerks',      left(v_set->>'vipPerks', 160),
    'offers',        coalesce(v_set->'offers', '{}'::jsonb),
    'golden',        v_golden,
    'seasons',       coalesce(v_set->'seasons', '[]'::jsonb),
    'referralPct',   coalesce((v_set->>'referralPct')::int, 0),
    'partyBonus',    coalesce((v_set->>'partyBonus')::int, 0),
    'deposit',       coalesce((v_set->>'depositForNoShow')::boolean, false)
                       and coalesce(v_set->'bank'->>'account', '') <> '',
    'photos',        coalesce(v_shop->'photos', '[]'::jsonb),
    'reviews', (
      select jsonb_build_object(
        'count', count(*),
        'avg', round(avg((payload->>'stars')::numeric), 1),
        'latest', coalesce((
          select jsonb_agg(x order by x->>'at' desc) from (
            select jsonb_build_object('stars', (e2.payload->>'stars')::int, 'text', e2.payload->>'text',
                                      'name', e2.payload->>'name', 'staffId', e2.payload->>'staffId',
                                      'at', e2.occurred_at) as x
            from sync.events e2
            where e2.group_id = v_g and e2.collection = 'hd_review'
              and not (v_hidden ? e2.id::text)
            order by e2.occurred_at desc limit 6) t), '[]'::jsonb))
      from sync.events
      where group_id = v_g and collection = 'hd_review' and not (v_hidden ? id::text))));
end $$;

-- ---------- Khách xem "Lịch của tôi", tem, VIP, thẻ liệu trình ----------
create or replace function public.nc_hd_me(p_slug text, p_token text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_link core.hd_links := private.hd_link(p_slug, p_token); v_ids text[]; v_out jsonb;
begin
  v_ids := private.hd_customer_ids(v_link.group_id, v_link.phone9);
  with b as (
    select data from sync.records
    where group_id = v_link.group_id and collection = 'booking' and not deleted
      and data->>'customerId' = any (v_ids)
      and (data->>'startAt')::bigint > private.hd_now_ms() - 400::bigint * 86400000
  )
  select jsonb_build_object(
    'ref', v_link.ref_code,
    'name', (select data->>'name' from sync.records
             where group_id = v_link.group_id and collection = 'customer' and id::text = any (v_ids)
             order by server_updated_at desc limit 1),
    'visits', (select count(*) from b where data->>'status' = 'completed'),
    'spend', (select coalesce(sum((data->'payment'->>'amount')::numeric), 0) from b where data->>'status' = 'completed'),
    'noShows', (select count(*) from b where data->>'status' = 'no_show'),
    'bonusStamps', (select coalesce(sum((data->>'bonusStamps')::int), 0) from sync.records
                    where group_id = v_link.group_id and collection = 'customer' and id::text = any (v_ids)),
    'packages', (select coalesce(jsonb_agg(p), '[]'::jsonb) from sync.records r,
                   jsonb_array_elements(coalesce(r.data->'packages', '[]'::jsonb)) p
                 where r.group_id = v_link.group_id and r.collection = 'customer' and r.id::text = any (v_ids)),
    'bookings', (select coalesce(jsonb_agg(jsonb_build_object(
                   'id', data->>'id', 'code', data->>'code', 'startAt', (data->>'startAt')::bigint,
                   'endAt', (data->>'endAt')::bigint, 'status', data->>'status',
                   'serviceIds', data->'serviceIds', 'staffId', data->>'staffId',
                   'discountPct', (data->>'discountPct')::int,
                   'amount', (data->'payment'->>'amount')::numeric)
                   order by (data->>'startAt')::bigint desc), '[]'::jsonb)
                 from (select data from b order by (data->>'startAt')::bigint desc limit 100) x),
    'reviewed', (select coalesce(jsonb_agg(payload->>'bookingId'), '[]'::jsonb) from sync.events
                 where group_id = v_link.group_id and collection = 'hd_review'
                   and payload->>'phone9' = v_link.phone9),
    'pending', (select coalesce(jsonb_agg(jsonb_build_object(
                  'bookingId', payload->>'bookingId', 'action', payload->>'action',
                  'startAt', (payload->>'startAt')::bigint, 'at', occurred_at)), '[]'::jsonb)
                from sync.events
                where group_id = v_link.group_id and collection = 'hd_change'
                  and payload->>'phone9' = v_link.phone9 and occurred_at > now() - interval '2 days'))
  into v_out;
  return v_out;
end $$;

-- Lịch của khách theo link (dùng chung cho đổi giờ, hủy, đánh giá).
create or replace function private.hd_my_booking(v_link core.hd_links, p_booking text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select data from sync.records
  where group_id = v_link.group_id and collection = 'booking' and not deleted
    and id::text = p_booking
    and data->>'customerId' = any (private.hd_customer_ids(v_link.group_id, v_link.phone9))
$$;

-- ---------- Khách tự hủy / đổi giờ (trong hạn cancelBeforeH của tiệm) ----------
create or replace function public.nc_hd_change(p_slug text, p_token text, p_booking text,
                                               p_action text, p_start bigint default null)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_link core.hd_links := private.hd_link(p_slug, p_token); v_b jsonb; v_shop jsonb;
        v_h int; v_start bigint; v_end bigint; v_now bigint := private.hd_now_ms(); v_n int;
begin
  if p_action not in ('cancel', 'move') then raise exception 'bad_action'; end if;
  v_b := private.hd_my_booking(v_link, p_booking);
  if v_b is null then raise exception 'not_found'; end if;
  if v_b->>'status' <> 'confirmed' then raise exception 'not_open'; end if;
  v_shop := private.hd_shop(v_link.group_id);
  v_h := coalesce((v_shop->'settings'->>'cancelBeforeH')::int, 2);
  v_start := (v_b->>'startAt')::bigint;
  if v_start - v_now < v_h::bigint * 3600000 then raise exception 'too_late'; end if;

  select count(*) into v_n from sync.events
  where group_id = v_link.group_id and collection = 'hd_change'
    and payload->>'phone9' = v_link.phone9 and occurred_at > now() - interval '24 hours';
  if v_n >= 5 then raise exception 'rate_limited'; end if;

  if p_action = 'move' then
    v_end := p_start + ((v_b->>'endAt')::bigint - v_start);
    if p_start is null
       or p_start < v_now + coalesce((v_shop->'settings'->>'minLeadMin')::int, 60)::bigint * 60000
       or not private.hd_horizon_ok(v_shop, p_start) then
      raise exception 'bad_time';
    end if;
    if exists (
        select 1 from sync.records
        where group_id = v_link.group_id and collection = 'booking' and not deleted
          and id::text <> p_booking and data->>'staffId' = v_b->>'staffId'
          and data->>'status' in ('confirmed','checked_in','in_service')
          and (data->>'startAt')::bigint < v_end and (data->>'endAt')::bigint > p_start) then
      raise exception 'slot_taken';
    end if;
  end if;

  insert into sync.events (id, group_id, collection, entity_id, payload, occurred_at, device_id, created_by)
  select gen_random_uuid(), v_link.group_id, 'hd_change', null,
         jsonb_build_object('bookingId', p_booking, 'action', p_action, 'phone9', v_link.phone9,
                            'startAt', p_start, 'endAt', v_end),
         now(), '00000000-0000-0000-0000-000000000000', g.owner_id
  from core.groups g where g.id = v_link.group_id;
  perform realtime.send(jsonb_build_object('device', 'web', 'n', 1), 'changed', 'sync:' || v_link.group_id::text, true);
  return jsonb_build_object('ok', true);
end $$;

-- ---------- Đánh giá thật: chỉ khách đã làm xong lịch đó, mỗi lịch một lần ----------
create or replace function public.nc_hd_review(p_slug text, p_token text, p_booking text,
                                               p_stars int, p_text text default null)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_link core.hd_links := private.hd_link(p_slug, p_token); v_b jsonb; v_name text;
begin
  if p_stars is null or p_stars not between 1 and 5 then raise exception 'bad_stars'; end if;
  v_b := private.hd_my_booking(v_link, p_booking);
  if v_b is null then raise exception 'not_found'; end if;
  if v_b->>'status' <> 'completed'
     or (v_b->>'startAt')::bigint < private.hd_now_ms() - 60::bigint * 86400000 then
    raise exception 'not_open';
  end if;
  if exists (select 1 from sync.events where group_id = v_link.group_id and collection = 'hd_review'
             and payload->>'bookingId' = p_booking) then
    raise exception 'already';
  end if;
  select split_part(trim(data->>'name'), ' ', -1) into v_name from sync.records
  where group_id = v_link.group_id and collection = 'customer' and id::text = v_b->>'customerId';

  insert into sync.events (id, group_id, collection, entity_id, payload, occurred_at, device_id, created_by)
  select gen_random_uuid(), v_link.group_id, 'hd_review', null,
         jsonb_build_object('bookingId', p_booking, 'stars', p_stars, 'phone9', v_link.phone9,
                            'text', nullif(left(trim(coalesce(p_text, '')), 300), ''),
                            'name', left(coalesce(v_name, 'Khách'), 30), 'staffId', v_b->>'staffId'),
         now(), '00000000-0000-0000-0000-000000000000', g.owner_id
  from core.groups g where g.id = v_link.group_id;
  perform realtime.send(jsonb_build_object('device', 'web', 'n', 1), 'changed', 'sync:' || v_link.group_id::text, true);
  return jsonb_build_object('ok', true);
end $$;

-- ---------- Danh sách chờ khi ngày đó đã kín ----------
-- p: {name, phone, date 'YYYY-MM-DD', serviceIds[], staffId?, note?}
create or replace function public.nc_hd_waitlist(p_slug text, p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_g uuid := private.booking_group(p_slug); v_phone text := regexp_replace(coalesce(p->>'phone', ''), '[^0-9+]', '', 'g');
        v_day date; v_n int;
begin
  if v_g is null then raise exception 'not_found'; end if;
  perform public.nc_booking_page(p_slug);   -- tiệm còn nhận đặt online
  if v_phone !~ '^(\+?84|0)[35789][0-9]{8}$' then raise exception 'bad_phone'; end if;
  if char_length(trim(coalesce(p->>'name', ''))) < 2 then raise exception 'bad_name'; end if;
  if coalesce(p->>'date', '') !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'bad_time'; end if;
  v_day := (p->>'date')::date;
  if v_day < private.hd_today() or v_day > private.hd_today() + 120 then raise exception 'bad_time'; end if;
  select count(*) into v_n from sync.events
  where group_id = v_g and collection = 'hd_waitlist'
    and payload->>'phone' = v_phone and occurred_at > now() - interval '24 hours';
  if v_n >= 3 then raise exception 'rate_limited'; end if;

  insert into sync.events (id, group_id, collection, entity_id, payload, occurred_at, device_id, created_by)
  select gen_random_uuid(), v_g, 'hd_waitlist', null,
         jsonb_build_object('name', left(trim(p->>'name'), 60), 'phone', v_phone, 'date', v_day::text,
                            'serviceIds', coalesce(p->'serviceIds', '[]'::jsonb),
                            'staffId', nullif(p->>'staffId', ''), 'note', left(coalesce(p->>'note', ''), 200)),
         now(), '00000000-0000-0000-0000-000000000000', g.owner_id
  from core.groups g where g.id = v_g;
  perform realtime.send(jsonb_build_object('device', 'web', 'n', 1), 'changed', 'sync:' || v_g::text, true);
  return jsonb_build_object('ok', true);
end $$;

-- ---------- Đặt lịch: thêm mùa lễ, đi cùng bạn, mã giới thiệu, cọc ----------
-- p: {name, phone, serviceIds[], staffId?, startAt(ms), note?, ref?, party?: [tên bạn, tối đa 2]}
create or replace function public.nc_booking_request(p_slug text, p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_g uuid := private.booking_group(p_slug); v_owner uuid;
        v_phone text := regexp_replace(coalesce(p->>'phone', ''), '[^0-9+]', '', 'g');
        v_name text := left(trim(coalesce(p->>'name', '')), 60);
        v_start bigint := (p->>'startAt')::bigint; v_dur int; v_end bigint;
        v_staff text := nullif(p->>'staffId', ''); v_lead int; v_n int; v_id uuid := gen_random_uuid();
        v_now_ms bigint := private.hd_now_ms(); v_page jsonb; v_shop jsonb;
        v_ref_phone text; v_party jsonb := '[]'::jsonb; v_friend text;
        v_noshow int; v_deposit jsonb; v_out jsonb;
begin
  if v_g is null then raise exception 'not_found'; end if;
  if v_phone !~ '^(\+?84|0)[35789][0-9]{8}$' then raise exception 'bad_phone'; end if;
  if char_length(v_name) < 2 then raise exception 'bad_name'; end if;

  v_page := public.nc_booking_page(p_slug);          -- also checks the shop accepts self booking
  v_shop := private.hd_shop(v_g);
  v_lead := (v_page->'shop'->>'minLeadMin')::int;
  if v_start is null or v_start < v_now_ms + v_lead * 60000 or not private.hd_horizon_ok(v_shop, v_start) then
    raise exception 'bad_time';
  end if;

  select sum((s->>'durationMin')::int) into v_dur
  from jsonb_array_elements(v_page->'services') s
  where s->>'id' in (select jsonb_array_elements_text(p->'serviceIds'));
  if coalesce(v_dur, 0) = 0 then raise exception 'bad_service'; end if;
  v_end := v_start + v_dur::bigint * 60000;

  if v_staff is not null and exists (
      select 1 from jsonb_array_elements(v_page->'busy') b
      where b->>'staffId' = v_staff
        and (b->>'startAt')::bigint < v_end and (b->>'endAt')::bigint > v_start) then
    raise exception 'slot_taken';
  end if;

  select count(*) into v_n from sync.events
  where group_id = v_g and collection = 'web_booking' and payload->>'partyOf' is null
    and payload->>'phone' = v_phone and occurred_at > now() - interval '24 hours';
  if v_n >= 3 then raise exception 'rate_limited'; end if;
  select count(*) into v_n from sync.events
  where group_id = v_g and collection = 'web_booking' and occurred_at > now() - interval '24 hours';
  if v_n >= 300 then raise exception 'busy'; end if;

  -- Mã giới thiệu của khách quen (không tự giới thiệu chính mình).
  if coalesce(p->>'ref', '') <> '' then
    select phone9 into v_ref_phone from core.hd_links
    where group_id = v_g and ref_code = upper(p->>'ref') and phone9 <> private.hd_phone9(v_phone);
  end if;

  -- Đi cùng bạn: tối đa 2 người, mỗi người một lịch cùng giờ.
  if jsonb_typeof(p->'party') = 'array' then
    select coalesce(jsonb_agg(left(trim(x), 60)), '[]'::jsonb) into v_party
    from (select x from jsonb_array_elements_text(p->'party') x where char_length(trim(x)) >= 2 limit 2) t;
  end if;

  -- Cọc qua VietQR: tiệm bật, có tài khoản nhận, khách đã bỏ hẹn từ 2 lần.
  if coalesce((v_shop->'settings'->>'depositForNoShow')::boolean, false)
     and coalesce(v_shop->'settings'->'bank'->>'account', '') <> '' then
    select count(*) into v_noshow from sync.records
    where group_id = v_g and collection = 'booking' and not deleted and data->>'status' = 'no_show'
      and data->>'customerId' = any (private.hd_customer_ids(v_g, private.hd_phone9(v_phone)));
    if v_noshow >= 2 then
      v_deposit := jsonb_build_object(
        'amount', greatest(coalesce((v_shop->'settings'->>'depositAmount')::int, 50000), 10000),
        'bin', v_shop->'settings'->'bank'->>'bin', 'account', v_shop->'settings'->'bank'->>'account',
        'holder', v_shop->'settings'->'bank'->>'holder',
        'info', 'HD ' || upper(left(replace(v_id::text, '-', ''), 6)));
    end if;
  end if;

  select owner_id into v_owner from core.groups where id = v_g;
  insert into sync.events (id, group_id, collection, entity_id, payload, occurred_at, device_id, created_by)
  values (v_id, v_g, 'web_booking', null,
          jsonb_strip_nulls(jsonb_build_object('name', v_name, 'phone', v_phone,
                             'serviceIds', p->'serviceIds', 'staffId', v_staff,
                             'startAt', v_start, 'endAt', v_end,
                             'note', left(coalesce(p->>'note', ''), 200),
                             'src', nullif(left(coalesce(p->>'src', ''), 12), ''),
                             'refPhone9', v_ref_phone,
                             'partySize', case when jsonb_array_length(v_party) > 0 then jsonb_array_length(v_party) + 1 end,
                             'deposit', v_deposit->'amount')),
          now(), '00000000-0000-0000-0000-000000000000', v_owner);

  for v_friend in select jsonb_array_elements_text(v_party) loop
    insert into sync.events (id, group_id, collection, entity_id, payload, occurred_at, device_id, created_by)
    values (gen_random_uuid(), v_g, 'web_booking', null,
            jsonb_build_object('name', v_friend, 'phone', v_phone, 'serviceIds', p->'serviceIds',
                               'staffId', null, 'startAt', v_start, 'endAt', v_end,
                               'note', 'Đi cùng ' || v_name, 'partyOf', v_id),
            now(), '00000000-0000-0000-0000-000000000000', v_owner);
  end loop;

  perform realtime.send(jsonb_build_object('device', 'web', 'n', 1), 'changed', 'sync:' || v_g::text, true);
  v_out := jsonb_build_object('ok', true, 'ref', upper(left(replace(v_id::text, '-', ''), 6)), 'id', v_id);
  if v_deposit is not null then v_out := v_out || jsonb_build_object('deposit', v_deposit); end if;
  return v_out;
end $$;

-- ---------- Ảnh tác phẩm, ảnh thợ: kho công khai, chủ tiệm ghi vào thư mục nhóm mình ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('hendep', 'hendep', true, 307200, array['image/jpeg','image/webp'])
on conflict (id) do nothing;

create or replace function private.hd_can_upload(p_name text) returns boolean
language plpgsql stable security definer set search_path = '' as $$
declare v_folder text := split_part(coalesce(p_name, ''), '/', 1);
begin
  if v_folder !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then return false; end if;
  return coalesce(private.group_role(v_folder::uuid), '') in ('owner','admin');
end $$;
grant execute on function private.hd_can_upload(text) to authenticated;

create policy "hendep owners upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'hendep' and private.hd_can_upload(name));
create policy "hendep owners update" on storage.objects for update to authenticated
  using (bucket_id = 'hendep' and private.hd_can_upload(name));
create policy "hendep owners delete" on storage.objects for delete to authenticated
  using (bucket_id = 'hendep' and private.hd_can_upload(name));

-- ---------- quyền ----------
do $$
declare f text;
begin
  foreach f in array array[
    'private.hd_phone9(text)', 'private.hd_now_ms()', 'private.hd_today()', 'private.hd_shop(uuid)',
    'private.hd_customer_ids(uuid,text)', 'private.hd_horizon_ok(jsonb,bigint)', 'private.hd_new_ref()',
    'private.hd_link(text,text)', 'private.hd_my_booking(core.hd_links,text)'] loop
    execute format('revoke execute on function %s from public, anon, authenticated', f);
  end loop;
  foreach f in array array[
    'public.nc_hd_shop(text)', 'public.nc_hd_me(text,text)',
    'public.nc_hd_change(text,text,text,text,bigint)', 'public.nc_hd_review(text,text,text,int,text)',
    'public.nc_hd_waitlist(text,jsonb)', 'public.nc_booking_page(text)', 'public.nc_booking_request(text,jsonb)'] loop
    execute format('revoke execute on function %s from public', f);
    execute format('grant execute on function %s to anon, authenticated', f);
  end loop;
  execute 'revoke execute on function public.nc_hd_token(uuid,text) from public, anon';
  execute 'grant execute on function public.nc_hd_token(uuid,text) to authenticated';
end $$;
