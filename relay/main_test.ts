import { handle } from './main.ts';

const ROOM = 'a'.repeat(64);

function opened(ws: WebSocket) {
  return new Promise<void>((ok, bad) => {
    ws.onopen = () => ok();
    ws.onerror = () => bad(new Error('ws error'));
  });
}

Deno.test('relay: luồng máy xem ↔ Hub có sid, "ready" và đóng', async () => {
  const ac = new AbortController();
  const server = Deno.serve({ port: 0, signal: ac.signal, onListen() {} }, handle);
  const base = `ws://127.0.0.1:${server.addr.port}`;

  const hub = new WebSocket(`${base}/hub?room=${ROOM}`);
  hub.binaryType = 'arraybuffer';
  await opened(hub);
  await new Promise((r) => setTimeout(r, 50));

  const hubMsgs: (string | Uint8Array)[] = [];
  let hubWait: (() => void) | null = null;
  hub.onmessage = (e) => {
    hubMsgs.push(typeof e.data === 'string' ? e.data : new Uint8Array(e.data));
    hubWait?.();
  };
  const nextHub = () =>
    new Promise<string | Uint8Array>((ok) => {
      if (hubMsgs.length) return ok(hubMsgs.shift()!);
      hubWait = () => {
        hubWait = null;
        ok(hubMsgs.shift()!);
      };
    });

  const view = new WebSocket(`${base}/view?room=${ROOM}&host=192.168.1.64&port=554`);
  view.binaryType = 'arraybuffer';
  const viewMsgs: (string | Uint8Array)[] = [];
  let viewWait: (() => void) | null = null;
  view.onmessage = (e) => {
    viewMsgs.push(typeof e.data === 'string' ? e.data : new Uint8Array(e.data));
    viewWait?.();
  };
  const nextView = () =>
    new Promise<string | Uint8Array>((ok) => {
      if (viewMsgs.length) return ok(viewMsgs.shift()!);
      viewWait = () => {
        viewWait = null;
        ok(viewMsgs.shift()!);
      };
    });
  await opened(view);

  const open = JSON.parse((await nextHub()) as string);
  if (open.t !== 'open' || open.host !== '192.168.1.64' || open.port !== 554) throw new Error(JSON.stringify(open));
  hub.send(JSON.stringify({ t: 'ready', sid: open.sid }));
  if (JSON.parse((await nextView()) as string).t !== 'ready') throw new Error('no ready');

  view.send(new TextEncoder().encode('OPTIONS rtsp://x RTSP/1.0'));
  const framed = (await nextHub()) as Uint8Array;
  if (new DataView(framed.buffer).getUint32(0) !== open.sid) throw new Error('sid');
  if (new TextDecoder().decode(framed.subarray(4)) !== 'OPTIONS rtsp://x RTSP/1.0') throw new Error('payload');

  const reply = new Uint8Array(4 + 3);
  new DataView(reply.buffer).setUint32(0, open.sid);
  reply.set([1, 2, 3], 4);
  hub.send(reply);
  const got = (await nextView()) as Uint8Array;
  if (got.join() !== '1,2,3') throw new Error('back');

  const closed = new Promise((r) => (view.onclose = r));
  hub.send(JSON.stringify({ t: 'close', sid: open.sid }));
  await closed;

  hub.close();
  await new Promise((r) => setTimeout(r, 50));
  ac.abort();
  await server.finished;
});

Deno.test('relay: từ chối phòng sai và máy xem khi chưa có Hub', async () => {
  const bad = handle(new Request('http://x/view?room=zz', { headers: { upgrade: 'websocket' } }));
  if (bad.status !== 400) throw new Error('room');
  const ac = new AbortController();
  const server = Deno.serve({ port: 0, signal: ac.signal, onListen() {} }, handle);
  const view = new WebSocket(`ws://127.0.0.1:${server.addr.port}/view?room=${'b'.repeat(64)}&host=10.0.0.2&port=554`);
  const code = await new Promise<number>((r) => (view.onclose = (e) => r(e.code)));
  if (code !== 4004) throw new Error(String(code));
  ac.abort();
  await server.finished;
});
