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
  const d = await crypto.subtle.digest("SHA-256", bytes as Uint8Array<ArrayBuffer>);
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
