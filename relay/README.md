# Relay xem từ xa (Mắt Nhà)

Máy chủ nhỏ nối máy xem với Hub (điện thoại cũ ở nhà) qua WebSocket. Nó chỉ chuyển byte, không đọc RTSP, không lưu gì.

- Chạy thử: `deno run --allow-net --allow-env=PORT relay/main.ts` (cổng `PORT`, mặc định 8080).
- Docker: `docker build -t mat-nha-relay relay && docker run -p 8080:8080 mat-nha-relay`.
- Đặt sau TLS (Caddy, Nginx, Cloudflare Tunnel…) để app dùng `wss://`. Không chạy được trên Supabase Edge Functions vì cần một tiến trình giữ cả hai đầu kết nối.
- Bật trong app: build Mắt Nhà với `EXPO_PUBLIC_MN_RELAY=wss://<tên miền>`.
- Kiểm tra: `GET /health` trả `ok <số phòng>`. Test: `deno test --allow-net --allow-env relay/`.

Giới hạn: 2.000 phòng, 16 luồng mỗi phòng; máy xem nhận chậm quá 4 MB thì luồng bị cắt (ExoPlayer tự nối lại).
Băng thông: mỗi người xem một luồng chính khoảng 1–4 Mbit/s đi qua máy chủ này.
