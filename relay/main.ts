/**
 * Relay xem từ xa của Mắt Nhà: nối máy xem với Hub (máy cũ ở nhà) qua WebSocket, chỉ chuyển byte.
 *
 *   /hub?room=R                     Hub giữ kết nối thường trực cho một địa điểm (phòng R).
 *   /view?room=R&host=H&port=P      Máy xem xin một luồng TCP tới camera H:P qua Hub của phòng R.
 *
 * Tin chữ (JSON) giữa relay và Hub: {t:"open",sid,host,port} → Hub; {t:"ready"|"close",sid} ← Hub.
 * Tin nhị phân relay ↔ Hub: 4 byte sid + dữ liệu. Relay ↔ máy xem: dữ liệu thô.
 *
 * Relay không đọc nội dung (RTSP có tài khoản camera riêng), không lưu gì. Phòng = sha256(mã chia sẻ + ":relay"),
 * chỉ người có mã chia sẻ mới tính ra được. Hub tự kiểm host:port có phải camera của nó không.
 *
 * Chạy: deno run --allow-net --allow-env relay/main.ts   (PORT, mặc định 8080). Đặt sau TLS (wss://).
 */

const PORT = Number(Deno.env.get('PORT') ?? 8080);
const MAX_ROOMS = 2000;
const MAX_VIEWS_PER_ROOM = 16;
/** Máy xem gửi chậm hơn Hub: quá ngưỡng này thì cắt luồng thay vì giữ trong bộ nhớ. */
const MAX_BUFFERED = 4 * 1024 * 1024;

type Room = { hub: WebSocket; views: Map<number, WebSocket>; nextSid: number };
const rooms = new Map<string, Room>();

const ROOM_RE = /^[0-9a-f]{64}$/;
const HOST_RE = /^(?:\d{1,3}\.){3}\d{1,3}$|^[a-zA-Z0-9.-]{1,253}$/;

function sidFrame(sid: number, data: Uint8Array): Uint8Array {
  const out = new Uint8Array(4 + data.length);
  new DataView(out.buffer).setUint32(0, sid);
  out.set(data, 4);
  return out;
}

const toBytes = (d: unknown): Uint8Array | null =>
  d instanceof ArrayBuffer ? new Uint8Array(d) : d instanceof Uint8Array ? d : null;

function closeView(room: Room, sid: number, tellHub: boolean) {
  const v = room.views.get(sid);
  if (!v) return;
  room.views.delete(sid);
  try {
    v.close(1000);
  } catch { /* đã đóng */ }
  if (tellHub && room.hub.readyState === WebSocket.OPEN) room.hub.send(JSON.stringify({ t: 'close', sid }));
}

function onHub(ws: WebSocket, id: string) {
  ws.binaryType = 'arraybuffer';
  ws.onopen = () => {
    const old = rooms.get(id);
    if (old) {
      for (const sid of [...old.views.keys()]) closeView(old, sid, false);
      try {
        old.hub.close(4000, 'replaced');
      } catch { /* */ }
    } else if (rooms.size >= MAX_ROOMS) {
      ws.close(4029, 'full');
      return;
    }
    rooms.set(id, { hub: ws, views: new Map(), nextSid: 1 });
  };
  ws.onmessage = (e) => {
    const room = rooms.get(id);
    if (!room || room.hub !== ws) return;
    if (typeof e.data === 'string') {
      let m: { t?: string; sid?: number };
      try {
        m = JSON.parse(e.data);
      } catch {
        return;
      }
      const v = typeof m.sid === 'number' ? room.views.get(m.sid) : undefined;
      if (!v) return;
      if (m.t === 'ready') v.send(JSON.stringify({ t: 'ready' }));
      else if (m.t === 'close') closeView(room, m.sid!, false);
      return;
    }
    const b = toBytes(e.data);
    if (!b || b.length < 4) return;
    const sid = new DataView(b.buffer, b.byteOffset, 4).getUint32(0);
    const v = room.views.get(sid);
    if (!v || v.readyState !== WebSocket.OPEN) return;
    if (v.bufferedAmount > MAX_BUFFERED) return closeView(room, sid, true);
    v.send(b.subarray(4));
  };
  ws.onclose = () => {
    const room = rooms.get(id);
    if (!room || room.hub !== ws) return;
    for (const sid of [...room.views.keys()]) closeView(room, sid, false);
    rooms.delete(id);
  };
}

function onView(ws: WebSocket, id: string, host: string, port: number) {
  ws.binaryType = 'arraybuffer';
  let sid = 0;
  ws.onopen = () => {
    const room = rooms.get(id);
    if (!room || room.hub.readyState !== WebSocket.OPEN) {
      ws.send(JSON.stringify({ t: 'close', why: 'no_hub' }));
      ws.close(4004, 'no_hub');
      return;
    }
    if (room.views.size >= MAX_VIEWS_PER_ROOM) {
      ws.close(4029, 'busy');
      return;
    }
    sid = room.nextSid;
    room.nextSid = (room.nextSid % 0x7fffffff) + 1;
    room.views.set(sid, ws);
    room.hub.send(JSON.stringify({ t: 'open', sid, host, port }));
  };
  ws.onmessage = (e) => {
    const room = rooms.get(id);
    const b = toBytes(e.data);
    if (!room || !sid || !b || room.views.get(sid) !== ws) return;
    if (room.hub.bufferedAmount > MAX_BUFFERED * 4) return closeView(room, sid, true);
    room.hub.send(sidFrame(sid, b));
  };
  ws.onclose = () => {
    const room = rooms.get(id);
    if (room && sid && room.views.get(sid) === ws) closeView(room, sid, true);
  };
}

export function handle(req: Request): Response {
  const url = new URL(req.url);
  if (url.pathname === '/health') return new Response(`ok ${rooms.size}`);
  if (req.headers.get('upgrade')?.toLowerCase() !== 'websocket') return new Response('Mắt Nhà relay', { status: 426 });
  const id = url.searchParams.get('room') ?? '';
  if (!ROOM_RE.test(id)) return new Response('bad room', { status: 400 });
  if (url.pathname === '/hub') {
    const { socket, response } = Deno.upgradeWebSocket(req, { idleTimeout: 60 });
    onHub(socket, id);
    return response;
  }
  if (url.pathname === '/view') {
    const host = url.searchParams.get('host') ?? '';
    const port = Number(url.searchParams.get('port') ?? 554);
    if (!HOST_RE.test(host) || !Number.isInteger(port) || port < 1 || port > 65535) {
      return new Response('bad target', { status: 400 });
    }
    const { socket, response } = Deno.upgradeWebSocket(req, { idleTimeout: 60 });
    onView(socket, id, host, port);
    return response;
  }
  return new Response('not found', { status: 404 });
}

if (import.meta.main) Deno.serve({ port: PORT }, handle);
