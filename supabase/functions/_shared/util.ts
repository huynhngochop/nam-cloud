import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2";

export function admin(): SupabaseClient {
  return createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
    { auth: { persistSession: false, autoRefreshToken: false } },
  );
}

/** Only pg_cron (with the vault secret) or CI (same secret) may trigger workers. */
export async function assertCron(req: Request, db: SupabaseClient): Promise<Response | null> {
  const secret = req.headers.get("x-cron-secret") ?? "";
  if (secret.length < 32) return json({ error: "unauthorized" }, 401);
  const { data, error } = await db.rpc("nc_verify_cron", { p_secret: secret });
  if (error || data !== true) return json({ error: "unauthorized" }, 401);
  return null;
}

export function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status, headers: { "Content-Type": "application/json" },
  });
}

export function fill(tpl: string, vars: Record<string, string>): string {
  return tpl.replace(/\{\{(\w+)\}\}/g, (_, k) => vars[k] ?? "");
}

export async function sha256Hex(bytes: Uint8Array): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", bytes as BufferSource);
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** Chạy tiếp sau khi đã trả lời (EdgeRuntime.waitUntil). Kiểu khai báo của EdgeRuntime không còn trong
 *  edge-runtime.d.ts mới nên gọi qua globalThis; ngoài Edge Runtime (test) thì chỉ bắt lỗi. */
export function waitUntil(p: Promise<unknown>): void {
  const rt = (globalThis as { EdgeRuntime?: { waitUntil(p: Promise<unknown>): void } }).EdgeRuntime;
  if (rt) rt.waitUntil(p);
  else p.catch((e) => console.error(JSON.stringify({ msg: "background_failed", error: String(e) })));
}
