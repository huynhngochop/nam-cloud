// content-publish — daily. For each app with approved items:
//   content/<app>/delta-v<N>.json   (new items only, cached forever)
//   content/<app>/full-v<N>.json    (everything published, for fresh installs)
//   content/<app>/manifest.json        (short cache; apps poll this ~1×/day)
// Apps download only deltas newer than their local version.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { admin, assertCron, json, sha256Hex } from "../_shared/util.ts";

// Newer releases of edge-runtime.d.ts no longer declare this global for `deno check`.
declare const EdgeRuntime: { waitUntil(p: Promise<unknown>): void };

// Plain JSON on purpose: the CDN compresses on the fly (gzip/br) and React Native
// fetch decodes transparently → no gunzip library in the app bundle.
const enc = (o: unknown) => new TextEncoder().encode(JSON.stringify(o));

const db = admin();
const BUCKET = "content";

Deno.serve(async (req) => {
  const denied = await assertCron(req, db);
  if (denied) return denied;

  const { data: pending, error } = await db.rpc("nc_publish_pending");
  if (error) return json({ error: error.message }, 500);
  if (!pending?.length) return json({ ok: true, published: [] });

  EdgeRuntime.waitUntil(publishAll(pending));
  return json({ ok: true, apps: pending.map((p: { app_id: string }) => p.app_id) }, 202);
});

type Pending = { app_id: string; next_version: number; count: number };

async function publishAll(list: Pending[]) {
  for (const p of list) {
    try {
      await publishApp(p);
      console.log(JSON.stringify({ msg: "published", ...p }));
    } catch (e) {
      console.error(JSON.stringify({ msg: "publish_failed", app: p.app_id, error: String(e) }));
    }
  }
}

async function upload(path: string, bytes: Uint8Array, type: string, cache: string) {
  const { error } = await db.storage.from(BUCKET).upload(path, bytes, {
    upsert: true, contentType: type, cacheControl: cache,
  });
  if (error) throw new Error(`upload ${path}: ${error.message}`);
}

async function publishApp({ app_id, next_version: v }: Pending) {
  // 1) delta
  const { data: delta, error: e1 } = await db.rpc("nc_publish_items", { p_app: app_id, p_only_approved: true });
  if (e1) throw e1;
  if (!delta?.length) return;
  const ids = (delta as { id: string }[]).map((d) => d.id);

  const deltaBytes = enc({ app: app_id, version: v, kind: "delta", items: delta });
  const deltaPath = `${app_id}/delta-v${v}.json`;
  await upload(deltaPath, deltaBytes, "application/json", "31536000"); // immutable
  const { error: e2 } = await db.rpc("nc_publish_commit", {
    p_app: app_id, p_version: v, p_kind: "delta", p_count: delta.length,
    p_path: deltaPath, p_sha: await sha256Hex(deltaBytes), p_bytes: deltaBytes.byteLength, p_ids: ids,
  });
  if (e2) throw e2;

  // 2) full snapshot (approved + published) for new installs
  const { data: all, error: e3 } = await db.rpc("nc_publish_items", { p_app: app_id, p_only_approved: false });
  if (e3) throw e3;
  const fullBytes = enc({ app: app_id, version: v, kind: "full", items: all });
  const fullPath = `${app_id}/full-v${v}.json`;
  await upload(fullPath, fullBytes, "application/json", "31536000");
  const { error: e4 } = await db.rpc("nc_publish_commit", {
    p_app: app_id, p_version: v, p_kind: "full", p_count: all.length,
    p_path: fullPath, p_sha: await sha256Hex(fullBytes), p_bytes: fullBytes.byteLength, p_ids: [],
  });
  if (e4) throw e4;

  // 3) manifest (small, short cache)
  const { data: manifest, error: e5 } = await db.rpc("nc_publish_manifest", { p_app: app_id });
  if (e5) throw e5;
  await upload(`${app_id}/manifest.json`, enc(manifest), "application/json", "300");
}
