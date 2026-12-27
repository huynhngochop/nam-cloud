/**
 * nam-cloud client — drop into any Năm App / QuickPOS (Expo, React Native).
 * Only dependency: @supabase/supabase-js. No gunzip / no extra native modules.
 *
 *   const cloud = createNamCloud({ url, publishableKey, app: "thanhtam", storage: AsyncStorage, deviceId });
 *   await cloud.ensureSession();          // anonymous user, no sign-up screen
 *   const me = await cloud.hello();       // groups + entitlement
 *   cloud.sync(groupId, adapter).start(); // offline-first sync loop
 *   await cloud.content(contentStore).update(); // daily AI content bundles
 */
import { createClient, type RealtimeChannel, type SupabaseClient } from "@supabase/supabase-js";

export type KV = {
  getItem(k: string): Promise<string | null>;
  setItem(k: string, v: string): Promise<void>;
  removeItem(k: string): Promise<void>;
};

export type Options = {
  url: string;
  publishableKey: string;
  app: string;
  deviceId: string;              // stable UUID stored on device
  storage: KV;                   // AsyncStorage / MMKV wrapper
  platform?: "android" | "ios";
  appVersion?: string;
};

// ---------------- sync types ----------------
export type LocalRecord = {
  collection: string; id: string; data: unknown; deleted?: boolean;
  updated_at: string;            // ISO, set by the device when the user edits
};
export type LocalEvent = {
  id: string;                    // UUIDv7, idempotency key
  collection: string; entity_id?: string; payload: unknown; occurred_at: string;
};
export type RemoteChange =
  | ({ kind: "r"; seq: number; device: string } & LocalRecord)
  | ({ kind: "e"; seq: number; device: string } & LocalEvent);

/** Implement once per app on top of expo-sqlite. */
export interface SyncAdapter {
  pending(limit: number): Promise<{ records: LocalRecord[]; events: LocalEvent[] }>;
  markPushed(records: LocalRecord[], events: LocalEvent[]): Promise<void>;
  /** Apply in ONE transaction; skip changes whose device === own deviceId if already local. */
  applyRemote(changes: RemoteChange[]): Promise<void>;
}

// ---------------- content types ----------------
export type ContentItem = {
  id: string; kind: string; topic: string; title: string;
  body: Record<string, unknown>; tags: string[]; updated_at: string;
};
export interface ContentStore {
  version(): Promise<number>;                 // 0 = only bundled content
  upsert(items: ContentItem[], version: number): Promise<void>;
}

const BATCH = 200;

export function createNamCloud(o: Options) {
  const sb: SupabaseClient = createClient(o.url, o.publishableKey, {
    auth: { storage: o.storage, persistSession: true, autoRefreshToken: true, detectSessionInUrl: false },
    realtime: { params: { eventsPerSecond: 2 } },
  });

  async function ensureSession() {
    const { data } = await sb.auth.getSession();
    if (data.session) return data.session;
    const { data: anon, error } = await sb.auth.signInAnonymously();
    if (error) throw error;
    return anon.session!;
  }

  async function rpc<T>(fn: string, args: Record<string, unknown>): Promise<T> {
    const { data, error } = await sb.rpc(fn, args);
    if (error) throw Object.assign(new Error(error.message), { code: error.code });
    return data as T;
  }

  const hello = () => rpc<{
    user_id: string;
    entitlement: { plan: string; expires_at: string | null } | null;
    groups: { id: string; kind: string; name: string; role: string; can_sync: boolean; members: number }[];
  }>("nc_hello", { p_app: o.app, p_device: o.deviceId, p_platform: o.platform ?? null, p_app_version: o.appVersion ?? null });

  const groups = {
    create: (kind: "personal" | "family" | "shop", name: string) =>
      rpc<{ id: string }>("nc_create_group", { p_app: o.app, p_kind: kind, p_name: name }),
    invite: (groupId: string) => rpc<{ code: string; expires_at: string }>("nc_create_invite", { p_group: groupId }),
    join: (code: string) => rpc<{ id: string; name: string }>("nc_join_group", { p_code: code }),
    leave: (groupId: string) => rpc<void>("nc_leave_group", { p_group: groupId }),
    remove: (groupId: string, userId: string) => rpc<void>("nc_remove_member", { p_group: groupId, p_user: userId }),
  };

  // ---------------- sync engine ----------------
  function sync(groupId: string, db: SyncAdapter) {
    const cursorKey = `nc:cursor:${o.app}:${groupId}`;
    let channel: RealtimeChannel | null = null;
    let running = false, again = false, timer: ReturnType<typeof setTimeout> | null = null;

    async function once() {
      if (running) { again = true; return; }
      running = true;
      try {
        // push local changes in batches
        for (;;) {
          const { records, events } = await db.pending(BATCH);
          if (!records.length && !events.length) break;
          const res = await rpc<{ conflicts: RemoteChange[] }>("nc_sync_push", {
            p_group: groupId, p_device: o.deviceId, p_records: records, p_events: events,
          });
          await db.markPushed(records, events);
          if (res.conflicts?.length) {
            await db.applyRemote(res.conflicts.map((c) => ({ ...c, kind: "r" } as RemoteChange)));
          }
          if (records.length + events.length < BATCH) break;
        }
        // pull remote changes
        let cursor = Number((await o.storage.getItem(cursorKey)) ?? 0);
        for (;;) {
          const page = await rpc<{ changes: RemoteChange[]; cursor: number; has_more: boolean }>(
            "nc_sync_pull", { p_group: groupId, p_cursor: cursor, p_limit: 500 });
          if (page.changes.length) await db.applyRemote(page.changes);
          cursor = page.cursor;
          await o.storage.setItem(cursorKey, String(cursor));
          if (!page.has_more) break;
        }
      } finally {
        running = false;
        if (again) { again = false; schedule(300); }
      }
    }

    function schedule(ms = 1500) {               // debounce bursts of edits / pokes
      if (timer) clearTimeout(timer);
      timer = setTimeout(() => { timer = null; once().catch(() => {}); }, ms);
    }

    return {
      /** Call after every local write. */
      changed: () => schedule(),
      now: once,
      async start() {
        await sb.realtime.setAuth((await sb.auth.getSession()).data.session?.access_token ?? null);
        channel = sb.channel(`sync:${groupId}`, { config: { private: true } })
          .on("broadcast", { event: "changed" }, (m) => {
            if ((m.payload as { device?: string })?.device !== o.deviceId) schedule(500);
          })
          .subscribe();
        await once().catch(() => {});
      },
      /** Call when app goes to background → frees the realtime connection. */
      async stop() {
        if (timer) clearTimeout(timer);
        if (channel) await sb.removeChannel(channel);
        channel = null;
      },
    };
  }

  // ---------------- AI content bundles ----------------
  function content(store: ContentStore) {
    const base = `${o.url}/storage/v1/object/public/content/${o.app}`;
    const checkedKey = `nc:content-checked:${o.app}`;
    // Server-side throttle: manifest.min_hours (core.settings 'content_min_hours') stretches the check interval.
    const waitKey = `nc:content-wait:${o.app}`;
    type Manifest = {
      latest: number;
      min_hours?: number | null;
      full: { version: number; path: string } | null;
      deltas: { version: number; path: string; count: number }[];
    };

    return {
      /** Cheap: at most one manifest request per `minHours` (default one month; owner rule 2026-12-27). */
      async update(minHours = 720): Promise<{ from: number; to: number } | null> {
        const last = Number((await o.storage.getItem(checkedKey)) ?? 0);
        const wait = Math.max(minHours, Number((await o.storage.getItem(waitKey)) ?? 0) || 0);
        if (Date.now() - last < wait * 3600_000) return null;

        const res = await fetch(`${base}/manifest.json`, { headers: { Accept: "application/json" } });
        await o.storage.setItem(checkedKey, String(Date.now()));
        if (!res.ok) return null;                     // 404 = nothing published yet
        const m = (await res.json()) as Manifest;
        const mh = typeof m.min_hours === "number" && m.min_hours > 0 ? Math.min(m.min_hours, 2160) : 0;
        await o.storage.setItem(waitKey, String(mh));
        const from = await store.version();
        if (m.latest <= from) return null;

        const needed = m.deltas.filter((d) => d.version > from);
        const gap = !m.deltas.length || m.deltas[0].version > from + 1;
        if ((from === 0 || gap) && m.full) {          // fresh install or too far behind
          const full = await (await fetch(`${o.url}/storage/v1/object/public/content/${m.full.path}`)).json();
          await store.upsert(full.items, m.full.version);
        } else {
          for (const d of needed) {
            const delta = await (await fetch(`${o.url}/storage/v1/object/public/content/${d.path}`)).json();
            await store.upsert(delta.items, d.version);
          }
        }
        return { from, to: m.latest };
      },
    };
  }

  return { supabase: sb, ensureSession, hello, groups, sync, content };
}
