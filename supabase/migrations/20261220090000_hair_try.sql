-- Tóc Hợp (nam-app apps/hair-style): Cổng AI tạo ảnh thử tóc như thật ("hair-try", Gemini sửa ảnh).
-- Ảnh chỉ đi qua bộ nhớ của Edge Function, không lưu. Mỗi ảnh tốn tiền (~0,04 USD) nên có thêm trần theo tính năng
-- (feature_daily) ngoài trần chung global_daily, và trả lại lượt cho người dùng khi tạo ảnh hỏng.

insert into core.apps (id, name, sync_plans, max_group_members) values
  ('tochop', 'Tóc Hợp', '{pro}', 1)
on conflict (id) do nothing;

-- Thêm trần theo tính năng: settings.gateway.feature_daily = { "<feature>": số lần/ngày cho mọi người cộng lại }.
create or replace function public.nc_gateway_take(p_who text, p_feature text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s jsonb := private.setting('gateway');
        v_lim int := coalesce((s -> 'per_user_daily' ->> p_feature)::int, 0);
        v_glob int := coalesce((s ->> 'global_daily')::int, 3000);
        v_fcap int := (s -> 'feature_daily' ->> p_feature)::int;
        v_day date := (now() at time zone 'Asia/Ho_Chi_Minh')::date;
        v_total int; v_n int;
begin
  if v_lim <= 0 then return jsonb_build_object('ok', false, 'reason', 'unknown_feature'); end if;
  select coalesce(sum(n), 0) into v_total from core.gateway_usage where day = v_day;
  if v_total >= v_glob then return jsonb_build_object('ok', false, 'reason', 'global'); end if;
  if v_fcap is not null then
    select coalesce(sum(n), 0) into v_total from core.gateway_usage where day = v_day and feature = p_feature;
    if v_total >= v_fcap then return jsonb_build_object('ok', false, 'reason', 'feature'); end if;
  end if;
  insert into core.gateway_usage (day, who, feature, n) values (v_day, left(p_who, 80), p_feature, 1)
  on conflict (day, who, feature) do update set n = core.gateway_usage.n + 1
  returning n into v_n;
  if v_n > v_lim then return jsonb_build_object('ok', false, 'reason', 'user'); end if;
  return jsonb_build_object('ok', true, 'settings', s);
end $$;

-- Trả lại một lượt khi gọi model hỏng (người dùng không mất lượt vì lỗi máy chủ).
create or replace function public.nc_gateway_refund(p_who text, p_feature text) returns void
language sql security definer set search_path = '' as $$
  update core.gateway_usage set n = greatest(n - 1, 0)
  where day = (now() at time zone 'Asia/Ho_Chi_Minh')::date and who = left(p_who, 80) and feature = p_feature;
$$;

revoke execute on function public.nc_gateway_take(text, text) from public, anon, authenticated;
grant execute on function public.nc_gateway_take(text, text) to service_role;
revoke execute on function public.nc_gateway_refund(text, text) from public, anon, authenticated;
grant execute on function public.nc_gateway_refund(text, text) to service_role;

-- 6 ảnh/người/ngày, tối đa 150 ảnh/ngày cho cả app (≈ 6 USD/ngày). Model tạo ảnh đổi được ở đây, không cần deploy.
update core.settings
set value = jsonb_set(
        jsonb_set(value, '{per_user_daily,hair-try}', '6'::jsonb, true),
        '{feature_daily}', coalesce(value -> 'feature_daily', '{}'::jsonb) || '{"hair-try": 150}'::jsonb, true)
      || jsonb_build_object('image_models', coalesce(value -> 'image_models',
           '[{"provider":"gemini","model":"gemini-2.5-flash-image"},{"provider":"gemini","model":"gemini-3.1-flash-image-preview"}]'::jsonb)),
    updated_at = now()
where key = 'gateway';
