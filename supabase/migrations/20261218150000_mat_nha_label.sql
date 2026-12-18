-- Mắt Nhà: Cổng AI gắn nhãn ảnh sự kiện (mn-label). Ảnh chỉ đi qua, không lưu. 30 lần/người/ngày.
update core.settings
set value = jsonb_set(value, '{per_user_daily,mn-label}', '30'::jsonb, true), updated_at = now()
where key = 'gateway';
