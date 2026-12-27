-- Nút giảm từ xa băng thông Supabase (cached egress: mục tiêu dưới 4,9 GB/tháng cho cả tổ chức).
-- manifest.json của mỗi app có thêm "min_hours": app đã cài kiểm tra nội dung mới tối đa một lần mỗi min_hours giờ
-- (app tự lấy giá trị lớn hơn giữa số này và mặc định một tháng = 720 giờ). Không có dòng cài đặt thì min_hours = null: giữ như cũ.
--
-- Bật khi gần hạn mức (ví dụ 2 tháng một lần):
--   insert into core.settings (key, value) values ('content_min_hours', '1440')
--   on conflict (key) do update set value = excluded.value, updated_at = now();
-- Manifest mới có hiệu lực ở lần xuất bản kế tiếp (content-publish). Tắt: delete from core.settings where key = 'content_min_hours';

create or replace function public.nc_publish_manifest(p_app text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'app', p_app,
    'latest', coalesce(max(version) filter (where kind = 'delta'), 0),
    'generated_at', now(),
    'min_hours', (select case when jsonb_typeof(s.value) = 'number' then least(greatest((s.value #>> '{}')::numeric, 1), 2160) end
                  from core.settings s where s.key = 'content_min_hours'),
    'full', (select jsonb_build_object('version', version, 'path', path, 'sha256', sha256, 'bytes', bytes)
             from content.releases where app_id = p_app and kind = 'full'
             order by version desc limit 1),
    'deltas', coalesce((select jsonb_agg(jsonb_build_object(
                 'version', version, 'path', path, 'sha256', sha256, 'count', item_count)
                 order by version)
               from (select * from content.releases
                     where app_id = p_app and kind = 'delta'
                     order by version desc limit 60) d), '[]'::jsonb))
  from content.releases where app_id = p_app
$$;

revoke execute on function public.nc_publish_manifest(text) from public, anon, authenticated;
grant execute on function public.nc_publish_manifest(text) to service_role;
