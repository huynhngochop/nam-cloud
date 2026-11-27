# nam-cloud

Server dùng chung (Supabase Free) cho **Thành Tâm, Mẹo Nhà, QuickPOS** và các app Năm App khác.

- **Đồng bộ nhiều thiết bị**: offline-first, push/pull theo con trỏ `seq` do server cấp, mỗi bản ghi lấy bản sửa sau (last-write-wins), event cộng dồn không trùng (cho tồn kho, thanh toán). Realtime chỉ gửi tín hiệu "có thay đổi".
- **Nhóm**: gia đình (sổ giỗ chung), cửa hàng (nhiều nhân viên), mời bằng mã 8 ký tự. Chủ nhóm có gói trả phí thì cả nhóm được đồng bộ.
- **AI bổ sung nội dung**: pg_cron → hàng đợi pgmq → Edge Function `ai-enrich` (Gemini, dự phòng Groq) → kiểm tra dữ liệu → loại bài trùng bằng pgvector → duyệt (Mẹo Nhà tự duyệt, Thành Tâm duyệt tay) → `content-publish` xuất gói JSON lên Storage và CDN.
- **Bảo mật**: bảng nằm trong các schema không mở ra ngoài (`core`, `sync`, `content`). App chỉ gọi được các hàm RPC `nc_*`. RLS bật cho mọi bảng.

## Cấu trúc

```
supabase/
  migrations/      schema, RPC, cron (deploy tự động)
  functions/       ai-enrich, content-publish, _shared (LLM client)
  tests/           pgTAP (chạy trong CI)
client/namCloud.ts SDK cho app Expo (sync + tải nội dung)
.github/workflows/ ci · deploy · keepalive · backup
```

## Lịch chạy (giờ VN)

| Job | Giờ | Việc |
|---|---|---|
| ai-plan-daily | 02:00 | Xếp việc AI theo từng chủ đề (giới hạn `daily_item_budget`) |
| ai-worker | mỗi 2 phút | Chỉ gọi function khi hàng đợi có việc |
| content-publish | 04:00 | Xuất bài đã duyệt thành gói JSON |
| housekeeping | CN 03:00 | Dọn bản ghi đã xoá cũ, log cũ |
| keepalive (GitHub) | 08:17 | Ping để project free không bị tạm dừng |
| backup (GitHub) | CN 01:41 | Dump schema + dữ liệu, lưu 90 ngày |

## Thiết lập GitHub (1 lần)

**Settings → Secrets and variables → Actions**

| Loại | Tên | Giá trị |
|---|---|---|
| Secret | `SUPABASE_ACCESS_TOKEN` | supabase.com/dashboard/account/tokens |
| Secret | `SUPABASE_DB_PASSWORD` | Project Settings → Database (đặt lại nếu quên) |
| Secret | `GEMINI_API_KEY` | aistudio.google.com/apikey |
| Secret | `GROQ_API_KEY` | (tuỳ chọn) console.groq.com |
| Variable | `SUPABASE_PROJECT_REF` | `zmyniorgbzpconhyxhtu` |
| Variable | `SUPABASE_URL` | `https://zmyniorgbzpconhyxhtu.supabase.co` |
| Variable | `SUPABASE_PUBLISHABLE_KEY` | `sb_publishable_yfmsVT243YOV_VMKpgAtAQ_u0ZBIPxm` (khoá công khai, nhúng trong app) |

Tạo thêm environment `production` (Settings → Environments) nếu muốn bấm duyệt trước mỗi lần deploy.

## Vận hành hằng ngày

- **Sức khoẻ hệ thống**: SQL Editor → `select public.nc_health();`
- **Duyệt bài Thành Tâm**: Table Editor → schema `content` → `items`, lọc `status = draft`, đổi sang `approved` hoặc `rejected`. Hoặc gọi `nc_review(ids, 'approved')` nếu là admin.
- **Đổi model AI / ngân sách**: sửa dòng `llm` trong `core.settings`, không cần deploy lại.
- **Thêm chủ đề**: thêm dòng vào `content.topics`. Sửa prompt trong `content.prompts` (tăng `version`).
- **Cấp gói thử**: `select public.nc_grant_entitlement('<user_id>','thanhtam','pro', now()+interval '30 days');`

## Gắn vào app

```ts
import { createNamCloud } from "./namCloud";
const cloud = createNamCloud({ url, publishableKey, app: "meonha", deviceId, storage: AsyncStorage });
await cloud.ensureSession();
await cloud.content(meoStore).update();      // tối đa 1 request manifest / 12 giờ
```

Gói nội dung: `https://<ref>.supabase.co/storage/v1/object/public/content/<app>/manifest.json`

## Quản trị viên duyệt bài

Sau khi tạo tài khoản admin trong app (hoặc Authentication → Users → Add user):

```sql
insert into core.admins (user_id) values ('<user_id>');
```
