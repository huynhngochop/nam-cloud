-- =============================================================
-- nam-core · user questions → AI answers, AI gateway quotas,
-- Hẹn Đẹp online booking page.
-- =============================================================

-- ---------- per-app switches ----------
alter table core.apps
  add column if not exists accepts_questions boolean not null default false,
  add column if not exists auto_approve_answers boolean not null default false;

update core.apps set accepts_questions = true, auto_approve_answers = true  where id = 'meonha';
update core.apps set accepts_questions = true, auto_approve_answers = false where id = 'thanhtam';
-- Hẹn Đẹp: giá chưa chốt → đồng bộ nhiều máy mở cho mọi tiệm trong giai đoạn này.
update core.apps set sync_plans = '{}' where id = 'hendep';

-- =============================================================
-- 1) Questions users send from the app ("Gửi câu hỏi")
-- =============================================================
create table content.question_groups (
  id          uuid primary key default gen_random_uuid(),
  app_id      text not null references core.apps(id),
  canonical   text not null,
  samples     text[] not null default '{}',
  ask_count   int  not null default 1,
  embedding   extensions.vector(768),
  status      text not null default 'open' check (status in ('open','answered','rejected')),
  item_id     uuid references content.items(id) on delete set null,
  reject_reason text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index qgroups_open_idx on content.question_groups (app_id, status, ask_count desc);
create index qgroups_embedding_idx on content.question_groups
  using hnsw (embedding extensions.vector_cosine_ops);

create table content.questions (
  id         uuid primary key default gen_random_uuid(),
  app_id     text not null references core.apps(id),
  text       text not null check (char_length(text) between 6 and 300),
  norm       text not null,
  device_id  uuid not null,
  group_id   uuid references content.question_groups(id) on delete set null,
  status     text not null default 'new' check (status in ('new','grouped','answered','rejected')),
  created_at timestamptz not null default now()
);
create index questions_new_idx on content.questions (app_id, status, created_at);
create index questions_device_idx on content.questions (device_id, created_at desc);

alter table content.question_groups enable row level security;
alter table content.questions       enable row level security;

create or replace function private.norm_text(t text) returns text
language sql immutable set search_path = '' as $$
  select regexp_replace(lower(extensions.unaccent(trim(t))), '[^a-z0-9]+', ' ', 'g')
$$;

-- App → server. No login needed: device id + rate limits.
create or replace function public.nc_question_submit(p_app text, p_device uuid, p_text text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_text text := left(regexp_replace(trim(coalesce(p_text, '')), '\s+', ' ', 'g'), 300);
        v_norm text; v_id uuid; v_n int;
begin
  if not exists (select 1 from core.apps where id = p_app and accepts_questions) then
    raise exception 'app_not_accepting';
  end if;
  if char_length(v_text) < 6 then raise exception 'too_short'; end if;
  v_norm := private.norm_text(v_text);

  select id into v_id from content.questions
  where device_id = p_device and app_id = p_app and norm = v_norm
    and created_at > now() - interval '30 days' limit 1;
  if v_id is not null then
    return jsonb_build_object('id', v_id, 'duplicate', true);
  end if;

  select count(*) into v_n from content.questions
  where device_id = p_device and created_at > now() - interval '24 hours';
  if v_n >= 10 then raise exception 'rate_limited'; end if;
  select count(*) into v_n from content.questions
  where app_id = p_app and created_at > now() - interval '24 hours';
  if v_n >= 3000 then raise exception 'busy'; end if;

  insert into content.questions (app_id, text, norm, device_id)
  values (p_app, v_text, v_norm, p_device) returning id into v_id;
  return jsonb_build_object('id', v_id, 'duplicate', false);
end $$;

-- App asks "did my questions get answers?" Only its own ids (device must match).
create or replace function public.nc_question_status(p_device uuid, p_ids uuid[])
returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', q.id,
    'status', case when q.status = 'answered' and i.status <> 'published' then 'grouped' else q.status end,
    'item_id', case when i.status = 'published' then i.id end,
    'title', case when i.status = 'published' then i.title end,
    'reason', g.reject_reason)), '[]'::jsonb)
  from content.questions q
  left join content.question_groups g on g.id = q.group_id
  left join content.items i on i.id = g.item_id
  where q.device_id = p_device and q.id = any (p_ids[1:50])
$$;

grant execute on function public.nc_question_submit(text, uuid, text) to anon, authenticated;
grant execute on function public.nc_question_status(uuid, uuid[])     to anon, authenticated;

-- ---------- worker side (service_role) ----------
-- New questions waiting to be grouped.
create or replace function public.nc_q_pending(p_app text, p_n int default 30)
returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'text', text) order by created_at), '[]'::jsonb)
  from (select id, text, created_at from content.questions
        where app_id = p_app and status = 'new' order by created_at limit p_n) x
$$;

-- Attach each question to: an existing published item (already answered),
-- an existing group, or a new group. p_items: [{id, embedding:[768]}]
create or replace function public.nc_q_group(p_app text, p_items jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare it jsonb; v_emb extensions.vector; q content.questions;
        v_gid uuid; v_gsim float8; v_iid uuid; v_isim float8;
        n_item int := 0; n_join int := 0; n_new int := 0;
begin
  for it in select * from jsonb_array_elements(p_items) loop
    select * into q from content.questions where id = (it->>'id')::uuid and status = 'new';
    continue when q.id is null;
    v_emb := (it->>'embedding')::extensions.vector;

    -- already covered by published content?
    select i.id, 1 - (i.embedding operator(extensions.<=>) v_emb) into v_iid, v_isim
    from content.items i
    where i.app_id = p_app and i.status = 'published' and i.embedding is not null
    order by i.embedding operator(extensions.<=>) v_emb limit 1;

    select g.id, 1 - (g.embedding operator(extensions.<=>) v_emb) into v_gid, v_gsim
    from content.question_groups g
    where g.app_id = p_app and g.status in ('open','answered') and g.embedding is not null
    order by g.embedding operator(extensions.<=>) v_emb limit 1;

    if coalesce(v_gsim, 0) >= 0.88 then
      update content.question_groups
         set ask_count = ask_count + 1, updated_at = now(),
             samples = case when cardinality(samples) < 8 then array_append(samples, q.text) else samples end
       where id = v_gid;
      update content.questions
         set group_id = v_gid,
             status = (select case status when 'answered' then 'answered' when 'rejected' then 'rejected'
                              else 'grouped' end from content.question_groups where id = v_gid)
       where id = q.id;
      n_join := n_join + 1;
    elsif coalesce(v_isim, 0) >= 0.90 then
      insert into content.question_groups (app_id, canonical, samples, embedding, status, item_id)
      values (p_app, q.text, array[q.text], v_emb, 'answered', v_iid) returning id into v_gid;
      update content.questions set group_id = v_gid, status = 'answered' where id = q.id;
      n_item := n_item + 1;
    else
      insert into content.question_groups (app_id, canonical, samples, embedding)
      values (p_app, q.text, array[q.text], v_emb) returning id into v_gid;
      update content.questions set group_id = v_gid, status = 'grouped' where id = q.id;
      n_new := n_new + 1;
    end if;
  end loop;
  return jsonb_build_object('existing_item', n_item, 'joined', n_join, 'new_group', n_new);
end $$;

-- Most-asked open groups first.
create or replace function public.nc_q_open_groups(p_app text, p_n int default 2) returns jsonb
language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', id, 'canonical', canonical, 'samples', samples, 'ask_count', ask_count)), '[]'::jsonb)
  from (select * from content.question_groups
        where app_id = p_app and status = 'open'
        order by ask_count desc, created_at limit p_n) g
$$;

-- Store the AI answer (or rejection) for a group.
-- p_item: {title, body, tags, embedding} | null ; p_reason when rejected.
create or replace function public.nc_q_resolve(
  p_group uuid, p_model text, p_item jsonb, p_reason text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare g content.question_groups; a core.apps; v_item uuid;
begin
  select * into g from content.question_groups where id = p_group and status = 'open';
  if g.id is null then return jsonb_build_object('skipped', true); end if;
  select * into a from core.apps where id = g.app_id;

  if p_item is null then
    update content.question_groups set status = 'rejected', reject_reason = left(p_reason, 300),
           updated_at = now() where id = g.id;
    update content.questions set status = 'rejected' where group_id = g.id;
    return jsonb_build_object('rejected', true);
  end if;

  insert into content.items (app_id, kind, topic, title, body, tags, status, source, model, embedding)
  values (g.app_id, 'faq', 'Hỏi đáp', p_item->>'title', p_item->'body',
          coalesce(array(select jsonb_array_elements_text(p_item->'tags')), '{}'),
          case when a.auto_approve_answers then 'approved' else 'draft' end,
          'ai', p_model,
          case when jsonb_typeof(p_item->'embedding') = 'array'
               then (p_item->>'embedding')::extensions.vector end)
  returning id into v_item;

  update content.question_groups set status = 'answered', item_id = v_item, updated_at = now()
   where id = g.id;
  update content.questions set status = 'answered' where group_id = g.id;
  return jsonb_build_object('item_id', v_item);
end $$;

create or replace function private.enqueue_question_jobs() returns int
language plpgsql security definer set search_path = '' as $$
declare r record; n int := 0;
begin
  for r in
    select a.id from core.apps a
    where a.accepts_questions and (
      exists (select 1 from content.questions q where q.app_id = a.id and q.status = 'new')
      or exists (select 1 from content.question_groups g where g.app_id = a.id and g.status = 'open'))
  loop
    perform pgmq.send('ai_jobs', jsonb_build_object('kind', 'questions', 'app_id', r.id, 'round', 1));
    n := n + 1;
  end loop;
  return n;
end $$;

create or replace function public.nc_ai_prompt(p_key text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('prompt', to_jsonb(p), 'llm', private.setting('llm'))
  from content.prompts p where p.key = p_key
$$;

-- Worker re-queues itself while work remains (bounded by round).
create or replace function public.nc_ai_enqueue(p_message jsonb) returns bigint
language sql security definer set search_path = '' as $$
  select pgmq.send('ai_jobs', p_message)
$$;

-- Prompt for answering grouped questions. Same item shape as the app's content.
insert into content.prompts (key, version, system, template, schema) values
(
  'meonha_answer', 1,
  $s$Bạn là biên tập viên app "Mẹo Nhà". Người dùng gửi câu hỏi về việc nhà. Trả lời bằng MỘT mẹo thực tế,
an toàn, dùng đồ có sẵn ở Việt Nam, câu ngắn. Không quảng cáo nhãn hàng.
Đặt answerable = false (và ghi reason ngắn) nếu câu hỏi: không phải việc nhà/nội trợ; về y tế, thuốc, pháp lý, tài chính;
cần thợ chuyên môn mà tự làm nguy hiểm (sửa điện, gas, leo cao); vô nghĩa; hoặc bạn không chắc chắn.
Có rủi ro (hoá chất, điện, gas, trẻ nhỏ) thì phải ghi warnings. Không trộn các chất tẩy với nhau. Chỉ trả về JSON.$s$,
  $t$Câu hỏi (đã gộp các cách hỏi giống nhau, {{count}} người hỏi):
{{question}}
Các cách hỏi khác:
{{samples}}
Viết: title (≤ 70 ký tự, dạng mẹo), question (câu hỏi chuẩn), alt (2–5 cách hỏi khác), summary (1–2 câu),
steps (2–6 bước), materials, warnings, tags (2–4), category (một trong: kitchen, home, laundry, plants, saving, repair, devices, safety, pets).$t$,
  '{"type":"object","properties":{
     "answerable":{"type":"boolean"},"reason":{"type":"string"},
     "title":{"type":"string"},"question":{"type":"string"},
     "alt":{"type":"array","items":{"type":"string"}},
     "summary":{"type":"string"},
     "steps":{"type":"array","items":{"type":"string"}},
     "materials":{"type":"array","items":{"type":"string"}},
     "warnings":{"type":"array","items":{"type":"string"}},
     "tags":{"type":"array","items":{"type":"string"}},
     "category":{"type":"string","enum":["kitchen","home","laundry","plants","saving","repair","devices","safety","pets"]}},
   "required":["answerable"]}'::jsonb
),
(
  'thanhtam_answer', 1,
  $s$Bạn là biên tập viên app "Thành Tâm" về phong tục thờ cúng của người Việt. Người dùng gửi câu hỏi.
Trả lời ngắn gọn, trang nghiêm, ôn hoà, tôn trọng mọi truyền thống.
QUY TẮC BẮT BUỘC:
- KHÔNG viết, trích hay phỏng theo văn khấn, kinh, chú, sớ. Nếu cần, ghi "xem bài văn khấn trong app".
- KHÔNG khẳng định điều tâm linh là chắc chắn; dùng "theo quan niệm dân gian", "nhiều nơi".
- Nêu khác biệt vùng miền khi có; nhắc "mỗi nhà một nếp".
- KHÔNG phán vận hạn, không xem bói, không chọn giờ "tốt xấu" tuyệt đối, không đưa số tiền.
- Không bịa tên sách, chùa, người.
Đặt answerable = false (và ghi reason ngắn) nếu câu hỏi ngoài chủ đề thờ cúng/lễ/phong tục, xin văn khấn nguyên văn,
xem bói/vận hạn cá nhân, hoặc bạn không chắc chắn. Chỉ trả về JSON.$s$,
  $t$Câu hỏi (đã gộp các cách hỏi giống nhau, {{count}} người hỏi):
{{question}}
Các cách hỏi khác:
{{samples}}
Viết: title (≤ 80 ký tự), question (câu hỏi chuẩn), alt (2–5 cách hỏi khác), summary (1–2 câu trả lời thẳng),
sections (1–3 mục, heading + text 2–4 câu), notes (lưu ý), tags (2–4).$t$,
  '{"type":"object","properties":{
     "answerable":{"type":"boolean"},"reason":{"type":"string"},
     "title":{"type":"string"},"question":{"type":"string"},
     "alt":{"type":"array","items":{"type":"string"}},
     "summary":{"type":"string"},
     "sections":{"type":"array","items":{"type":"object",
        "properties":{"heading":{"type":"string"},"text":{"type":"string"}},"required":["heading","text"]}},
     "notes":{"type":"array","items":{"type":"string"}},
     "tags":{"type":"array","items":{"type":"string"}}},
   "required":["answerable"]}'::jsonb
)
on conflict (key) do nothing;

-- Group + answer questions every 6 hours (answers ship with the next daily publish).
select cron.schedule('questions-6h', '15 */6 * * *', $$ select private.enqueue_question_jobs() $$);

-- =============================================================
-- 2) AI gateway quotas (callAi from the apps, no API keys in apps)
-- =============================================================
create table core.gateway_usage (
  day     date not null default (now() at time zone 'Asia/Ho_Chi_Minh')::date,
  who     text not null,          -- x-user header or hashed IP
  feature text not null,
  n       int  not null default 0,
  primary key (day, who, feature)
);
alter table core.gateway_usage enable row level security;

insert into core.settings (key, value) values
  ('gateway', jsonb_build_object(
     'model',    jsonb_build_object('provider','gemini','model','gemini-3.5-flash-lite'),
     'fallback', jsonb_build_object('provider','gemini','model','gemini-3.8-flash'),
     'global_daily', 3000,
     'per_user_daily', jsonb_build_object(
        'ask', 30, 'promo', 20, 'price-board', 10, 'finance-intent', 60, 'finance-summary', 10))))
on conflict (key) do nothing;

-- Atomically take one unit of quota. Returns false when over a limit.
create or replace function public.nc_gateway_take(p_who text, p_feature text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare s jsonb := private.setting('gateway');
        v_lim int := coalesce((s -> 'per_user_daily' ->> p_feature)::int, 0);
        v_glob int := coalesce((s ->> 'global_daily')::int, 3000);
        v_day date := (now() at time zone 'Asia/Ho_Chi_Minh')::date;
        v_total int; v_n int;
begin
  if v_lim <= 0 then return jsonb_build_object('ok', false, 'reason', 'unknown_feature'); end if;
  select coalesce(sum(n), 0) into v_total from core.gateway_usage where day = v_day;
  if v_total >= v_glob then return jsonb_build_object('ok', false, 'reason', 'global'); end if;
  insert into core.gateway_usage (day, who, feature, n) values (v_day, left(p_who, 80), p_feature, 1)
  on conflict (day, who, feature) do update set n = core.gateway_usage.n + 1
  returning n into v_n;
  if v_n > v_lim then return jsonb_build_object('ok', false, 'reason', 'user'); end if;
  return jsonb_build_object('ok', true, 'settings', s);
end $$;

-- =============================================================
-- 3) Hẹn Đẹp online booking page
--    Shop data is the shop group's synced records (collections
--    shop/service/staff/booking). Requests land as sync events
--    'web_booking' that the shop's devices pull and confirm.
-- =============================================================
create table core.booking_pages (
  slug       text primary key check (slug ~ '^[a-z0-9][a-z0-9-]{2,39}$'),
  group_id   uuid not null unique references core.groups(id) on delete cascade,
  enabled    boolean not null default true,
  created_at timestamptz not null default now()
);
alter table core.booking_pages enable row level security;

create or replace function public.nc_booking_claim(p_group uuid, p_slug text, p_enabled boolean default true)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_slug text := lower(trim(p_slug)); v_owner uuid;
begin
  perform private.require_uid();
  if coalesce(private.group_role(p_group), '') not in ('owner','admin') then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select group_id into v_owner from core.booking_pages where slug = v_slug;
  if v_owner is not null and v_owner <> p_group then raise exception 'slug_taken'; end if;
  delete from core.booking_pages where group_id = p_group and slug <> v_slug;
  insert into core.booking_pages (slug, group_id, enabled) values (v_slug, p_group, p_enabled)
  on conflict (slug) do update set enabled = excluded.enabled;
  return jsonb_build_object('slug', v_slug, 'enabled', p_enabled);
end $$;
grant execute on function public.nc_booking_claim(uuid, text, boolean) to authenticated;

create or replace function private.booking_group(p_slug text) returns uuid
language sql stable security definer set search_path = '' as $$
  select group_id from core.booking_pages where slug = lower(trim(p_slug)) and enabled
$$;

-- Public page data: no customer names/phones, only busy time ranges.
create or replace function public.nc_booking_page(p_slug text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_g uuid := private.booking_group(p_slug); v_shop jsonb;
begin
  if v_g is null then raise exception 'not_found'; end if;
  select data into v_shop from sync.records
  where group_id = v_g and collection = 'shop' and not deleted
  order by server_updated_at desc limit 1;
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
               'staffIds', coalesce(data->'staffIds', '[]'::jsonb))
             order by coalesce((data->>'order')::int, 0))
      from sync.records
      where group_id = v_g and collection = 'service' and not deleted
        and coalesce((data->>'visible')::boolean, true)), '[]'::jsonb),
    'staff', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', data->>'id', 'name', data->>'name',
               'shiftFrom', data->>'shiftFrom', 'shiftTo', data->>'shiftTo'))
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
        and (data->>'endAt')::bigint > extract(epoch from now())::bigint * 1000
        and (data->>'startAt')::bigint < (extract(epoch from now() + interval '31 days'))::bigint * 1000), '[]'::jsonb)
      || coalesce((   -- requests not yet confirmed by the shop also block the slot
      select jsonb_agg(jsonb_build_object(
               'staffId', payload->>'staffId',
               'startAt', (payload->>'startAt')::bigint, 'endAt', (payload->>'endAt')::bigint))
      from sync.events
      where group_id = v_g and collection = 'web_booking'
        and occurred_at > now() - interval '2 days'
        and (payload->>'endAt')::bigint > extract(epoch from now())::bigint * 1000), '[]'::jsonb));
end $$;

-- Customer submits a request. p: {name, phone, serviceIds[], staffId?, startAt(ms), note?}
create or replace function public.nc_booking_request(p_slug text, p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_g uuid := private.booking_group(p_slug); v_owner uuid;
        v_phone text := regexp_replace(coalesce(p->>'phone', ''), '[^0-9+]', '', 'g');
        v_name text := left(trim(coalesce(p->>'name', '')), 60);
        v_start bigint := (p->>'startAt')::bigint; v_dur int; v_end bigint;
        v_staff text := nullif(p->>'staffId', ''); v_lead int; v_n int; v_id uuid := gen_random_uuid();
        v_now_ms bigint := (extract(epoch from now()) * 1000)::bigint; v_page jsonb;
begin
  if v_g is null then raise exception 'not_found'; end if;
  if v_phone !~ '^(\+?84|0)[35789][0-9]{8}$' then raise exception 'bad_phone'; end if;
  if char_length(v_name) < 2 then raise exception 'bad_name'; end if;

  v_page := public.nc_booking_page(p_slug);          -- also checks the shop accepts self booking
  v_lead := (v_page->'shop'->>'minLeadMin')::int;
  if v_start < v_now_ms + v_lead * 60000 or v_start > v_now_ms + 31::bigint * 86400000 then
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
  where group_id = v_g and collection = 'web_booking'
    and payload->>'phone' = v_phone and occurred_at > now() - interval '24 hours';
  if v_n >= 3 then raise exception 'rate_limited'; end if;
  select count(*) into v_n from sync.events
  where group_id = v_g and collection = 'web_booking' and occurred_at > now() - interval '24 hours';
  if v_n >= 300 then raise exception 'busy'; end if;

  select owner_id into v_owner from core.groups where id = v_g;
  insert into sync.events (id, group_id, collection, entity_id, payload, occurred_at, device_id, created_by)
  values (v_id, v_g, 'web_booking', null,
          jsonb_build_object('name', v_name, 'phone', v_phone,
                             'serviceIds', p->'serviceIds', 'staffId', v_staff,
                             'startAt', v_start, 'endAt', v_end,
                             'note', left(coalesce(p->>'note', ''), 200)),
          now(), '00000000-0000-0000-0000-000000000000', v_owner);

  perform realtime.send(jsonb_build_object('device', 'web', 'n', 1), 'changed', 'sync:' || v_g::text, true);
  return jsonb_build_object('ok', true, 'ref', upper(left(replace(v_id::text, '-', ''), 6)));
end $$;

grant execute on function public.nc_booking_page(text)          to anon, authenticated;
grant execute on function public.nc_booking_request(text, jsonb) to anon, authenticated;

do $$
declare f text;
begin
  foreach f in array array[
    'public.nc_q_pending(text,int)',
    'public.nc_q_group(text,jsonb)',
    'public.nc_q_open_groups(text,int)',
    'public.nc_q_resolve(uuid,text,jsonb,text)',
    'public.nc_ai_enqueue(jsonb)',
    'public.nc_ai_prompt(text)',
    'public.nc_gateway_take(text,text)'] loop
    execute format('revoke execute on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;
