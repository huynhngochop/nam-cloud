-- =============================================================
-- Mắt Nhà (app xem camera đa hãng, nam-app/apps/mat-nha)
--  1) Chia sẻ địa điểm cho gia đình: gói cấu hình camera ĐÃ MÃ HOÁ ĐẦU-CUỐI trên máy.
--     id = sha256(mã chia sẻ + ":id") (hex 64). Máy chủ không biết mã, không đọc được nội dung.
--  2) Sự kiện từ Hub (điện thoại cũ ở nhà) cho cả nhà: chỉ loại, giờ, id camera, nhãn ngắn. Không ảnh, không video.
--  3) Cổng AI: tính năng "mn-digest" (viết lại tóm tắt đêm qua từ thống kê sự kiện).
-- Bảng nằm trong schema core (không mở ra ngoài); app chỉ gọi RPC nc_mn_*.
-- =============================================================

insert into core.apps (id, name, sync_plans, max_group_members) values
  ('matnha', 'Mắt Nhà', '{pro}', 20)
on conflict (id) do nothing;

create table core.mn_shares (
  id         text primary key check (id ~ '^[0-9a-f]{64}$'),
  owner      uuid not null,
  data       text not null check (length(data) <= 262144),
  updated_at timestamptz not null default now()
);
alter table core.mn_shares enable row level security;

create table core.mn_events (
  id         bigint generated always as identity primary key,
  site       text not null check (site ~ '^[0-9a-f]{64}$'),
  cam        text not null check (length(cam) between 1 and 80),
  kind       text not null check (kind in ('person','vehicle','package','animal','motion','sound','tamper','offline','online','line')),
  at         timestamptz not null,
  label      text check (label is null or length(label) <= 60),
  created_at timestamptz not null default now()
);
create index mn_events_site_at on core.mn_events (site, at desc);
alter table core.mn_events enable row level security;

-- Chủ nhà đăng / cập nhật gói chia sẻ. Chỉ người tạo được ghi đè.
create or replace function public.nc_mn_share_put(p_id text, p_data text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := auth.uid();
begin
  if v_uid is null then raise exception 'auth required' using errcode = '28000'; end if;
  insert into core.mn_shares (id, owner, data) values (p_id, v_uid, p_data)
  on conflict (id) do update set data = excluded.data, updated_at = now()
    where core.mn_shares.owner = v_uid;
  if not found then raise exception 'not owner' using errcode = '42501'; end if;
  return jsonb_build_object('ok', true);
end $$;

-- Người nhà có mã thì tính được id và lấy gói (đã mã hoá).
create or replace function public.nc_mn_share_get(p_id text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('data', s.data, 'updated_at', s.updated_at)
  from core.mn_shares s where s.id = p_id;
$$;

create or replace function public.nc_mn_share_delete(p_id text) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  delete from core.mn_events where site = p_id
    and exists (select 1 from core.mn_shares s where s.id = p_id and s.owner = auth.uid());
  delete from core.mn_shares where id = p_id and owner = auth.uid();
  return jsonb_build_object('ok', found);
end $$;

-- Hub gửi sự kiện. Chỉ nhận cho địa điểm đang được chia sẻ; tối đa 3.000 sự kiện mỗi địa điểm mỗi ngày.
create or replace function public.nc_mn_event_add(p_site text, p_cam text, p_kind text, p_at timestamptz, p_label text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_n int;
begin
  if auth.uid() is null then raise exception 'auth required' using errcode = '28000'; end if;
  if not exists (select 1 from core.mn_shares where id = p_site) then
    return jsonb_build_object('ok', false, 'reason', 'not_shared');
  end if;
  select count(*) into v_n from core.mn_events where site = p_site and created_at > now() - interval '1 day';
  if v_n >= 3000 then return jsonb_build_object('ok', false, 'reason', 'limit'); end if;
  insert into core.mn_events (site, cam, kind, at, label)
  values (p_site, p_cam, p_kind, least(p_at, now() + interval '5 minutes'), nullif(left(coalesce(p_label, ''), 60), ''));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.nc_mn_events(p_site text, p_since timestamptz) returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('cam', e.cam, 'kind', e.kind, 'at', e.at, 'label', e.label) order by e.at), '[]'::jsonb)
  from (
    select * from core.mn_events
    where site = p_site and at > p_since and at > now() - interval '30 days'
    order by at limit 500
  ) e;
$$;

revoke execute on function public.nc_mn_share_put(text, text) from public, anon;
revoke execute on function public.nc_mn_share_get(text) from public, anon;
revoke execute on function public.nc_mn_share_delete(text) from public, anon;
revoke execute on function public.nc_mn_event_add(text, text, text, timestamptz, text) from public, anon;
revoke execute on function public.nc_mn_events(text, timestamptz) from public, anon;
grant execute on function public.nc_mn_share_put(text, text) to authenticated;
grant execute on function public.nc_mn_share_get(text) to authenticated;
grant execute on function public.nc_mn_share_delete(text) to authenticated;
grant execute on function public.nc_mn_event_add(text, text, text, timestamptz, text) to authenticated;
grant execute on function public.nc_mn_events(text, timestamptz) to authenticated;

-- Giữ sự kiện 30 ngày (lời hứa trong app).
select cron.schedule('mn-events-retention', '15 21 * * *', $$
  delete from core.mn_events where created_at < now() - interval '30 days';
$$);

-- Cổng AI: 10 lần tóm tắt mỗi người mỗi ngày.
update core.settings
set value = jsonb_set(value, '{per_user_daily,mn-digest}', '10'::jsonb, true), updated_at = now()
where key = 'gateway';
