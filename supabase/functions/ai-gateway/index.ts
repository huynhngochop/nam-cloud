// ai-gateway — the shared "Cổng AI" the apps call through callAi(feature, payload).
// URL: https://<ref>.supabase.co/functions/v1/ai-gateway/<feature>
// No API keys in apps. Per-user (x-user or hashed IP) and global daily quotas in core.gateway_usage.
// 429 = quota (app shows "hết lượt"), 4xx = feature off (app uses its no-AI path).
// Image features (image.ts) return { image, format }; a failed image call gives the user's quota unit back.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { admin, json } from "../_shared/util.ts";
import { generateJson, type LlmSettings, type ModelRef, type UsageLogger } from "../_shared/llm.ts";
import { FEATURES } from "./features.ts";
import { DEFAULT_IMAGE_MODELS, generateImage, IMAGE_FEATURES, NoImageError } from "./image.ts";

const db = admin();

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method" }, 405);
  const feature = new URL(req.url).pathname.split("/").filter(Boolean).pop() ?? "";
  const f = FEATURES[feature];
  const g = IMAGE_FEATURES[feature];
  if (!f && !g) return json({ error: "unknown_feature" }, 404);

  let payload: unknown;
  try {
    const raw = await req.text();
    if (raw.length > (f?.maxBytes ?? g?.maxBytes ?? 16_000)) return json({ error: "too_large" }, 413);
    payload = JSON.parse(raw);
  } catch {
    return json({ error: "bad_json" }, 400);
  }
  const input = f ? f.validate(payload) : g.validate(payload);
  if (!input) return json({ error: "bad_input" }, 400);

  const who = req.headers.get("x-user")?.slice(0, 64) || await ipHash(req);
  const { data: take, error } = await db.rpc("nc_gateway_take", { p_who: who, p_feature: feature });
  if (error) return json({ error: "quota_check" }, 503);
  if (!take?.ok) return json({ error: "quota", reason: take?.reason }, 429);

  const app = f?.app ?? g.app;
  const log: UsageLogger = async (u) => {
    await db.rpc("nc_ai_log", {
      p_app: app, p_provider: u.provider, p_model: u.model, p_purpose: `gw:${feature}`,
      p_in: u.tokensIn ?? null, p_out: u.tokensOut ?? null, p_ok: u.ok, p_error: u.error ?? null,
    });
  };

  if (g) {
    const s = take.settings as { image_models?: ModelRef[] };
    const models = Array.isArray(s.image_models) && s.image_models.length ? s.image_models : DEFAULT_IMAGE_MODELS;
    try {
      const img = await generateImage(models, g.prompt(input), g.images(input), log, 60_000, g.aspect?.(input));
      const format = img.mime === "image/png" ? "png" : img.mime === "image/webp" ? "webp" : "jpg";
      return json({ image: img.data, format });
    } catch (e) {
      await db.rpc("nc_gateway_refund", { p_who: who, p_feature: feature });
      if (e instanceof NoImageError) return json({ error: "no_image", reason: e.reason }, 422);
      console.error(JSON.stringify({ msg: "gateway_image_failed", feature, error: String(e).slice(0, 300) }));
      return json({ error: "upstream" }, 503);
    }
  }

  const s = take.settings as { model: ModelRef; fallback?: ModelRef };
  const llm: LlmSettings = {
    primary: s.model, fallback: s.fallback,
    embedding: { provider: "gemini", model: "gemini-embedding-001", dims: 768 },
  };
  try {
    const gen = await generateJson(llm, f.system, f.user(input), f.schema, log, 11_000, f.image?.(input));
    const out = f.clean(gen.json, input);
    if (!out) return json({ error: "bad_output" }, 502);
    return json(out);
  } catch (e) {
    console.error(JSON.stringify({ msg: "gateway_failed", feature, error: String(e) }));
    return json({ error: "upstream" }, 503);
  }
});

async function ipHash(req: Request): Promise<string> {
  const ip = (req.headers.get("x-forwarded-for") ?? "").split(",")[0].trim() || "unknown";
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`nam:${ip}`));
  return "ip:" + [...new Uint8Array(d)].slice(0, 10).map((b) => b.toString(16).padStart(2, "0")).join("");
}
