// Shared LLM client: Gemini primary → Gemini fallback → Groq (optional).
// Models come from core.settings('llm') so they can be changed without redeploy.

export type ModelRef = { provider: "gemini" | "groq"; model: string };
export type LlmSettings = {
  primary: ModelRef;
  fallback?: ModelRef;
  groq?: ModelRef;
  embedding: { provider: "gemini"; model: string; dims: number };
  max_jobs_per_run?: number;
};
export type GenResult = { json: unknown; model: string; provider: string; tokensIn?: number; tokensOut?: number };

const GEMINI = "https://generativelanguage.googleapis.com/v1beta";

class LlmError extends Error {
  constructor(msg: string, public status = 0, public retryable = false) { super(msg); }
}

/** Ảnh gửi kèm (chỉ Gemini đọc được ảnh). data = base64 không có tiền tố data:. */
export type InlineImage = { mime: "image/jpeg" | "image/png" | "image/webp"; data: string };

async function geminiGenerate(
  model: string, system: string, user: string, schema: unknown, timeoutMs: number, image?: InlineImage,
): Promise<GenResult> {
  const key = Deno.env.get("GEMINI_API_KEY");
  if (!key) throw new LlmError("GEMINI_API_KEY missing");
  const res = await fetch(`${GEMINI}/models/${model}:generateContent`, {
    method: "POST",
    headers: { "Content-Type": "application/json", "x-goog-api-key": key },
    body: JSON.stringify({
      systemInstruction: { parts: [{ text: system }] },
      contents: [{
        role: "user",
        parts: image ? [{ inlineData: { mimeType: image.mime, data: image.data } }, { text: user }] : [{ text: user }],
      }],
      generationConfig: {
        temperature: 0.8,
        responseMimeType: "application/json",
        responseSchema: schema,
      },
    }),
    signal: AbortSignal.timeout(timeoutMs),
  });
  if (!res.ok) {
    const body = await res.text();
    throw new LlmError(`gemini ${res.status}: ${body.slice(0, 300)}`, res.status,
      res.status === 429 || res.status >= 500 || res.status === 404);
  }
  const data = await res.json();
  const text = data?.candidates?.[0]?.content?.parts?.map((p: { text?: string }) => p.text ?? "").join("") ?? "";
  return {
    json: JSON.parse(text),
    model, provider: "gemini",
    tokensIn: data?.usageMetadata?.promptTokenCount,
    tokensOut: data?.usageMetadata?.candidatesTokenCount,
  };
}

async function groqGenerate(
  model: string, system: string, user: string, schema: unknown, timeoutMs: number,
): Promise<GenResult> {
  const key = Deno.env.get("GROQ_API_KEY");
  if (!key) throw new LlmError("GROQ_API_KEY missing");
  const res = await fetch("https://api.groq.com/openai/v1/chat/completions", {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: `Bearer ${key}` },
    body: JSON.stringify({
      model, temperature: 0.8,
      response_format: { type: "json_object" },
      messages: [
        { role: "system", content: `${system}\nTrả về JSON đúng schema: ${JSON.stringify(schema)}` },
        { role: "user", content: user },
      ],
    }),
    signal: AbortSignal.timeout(timeoutMs),
  });
  if (!res.ok) throw new LlmError(`groq ${res.status}: ${(await res.text()).slice(0, 300)}`, res.status);
  const data = await res.json();
  return {
    json: JSON.parse(data.choices[0].message.content),
    model, provider: "groq",
    tokensIn: data?.usage?.prompt_tokens, tokensOut: data?.usage?.completion_tokens,
  };
}

export type UsageLogger = (r: { provider: string; model: string; ok: boolean; error?: string; tokensIn?: number; tokensOut?: number }) => Promise<void>;

/** Try primary, then fallback, then Groq. Logs every attempt. */
export async function generateJson(
  s: LlmSettings, system: string, user: string, schema: unknown, log: UsageLogger,
  timeoutMs = 100_000, image?: InlineImage,
): Promise<GenResult> {
  // Có ảnh: chỉ Gemini (Groq trong chuỗi dự phòng không đọc ảnh).
  const chain = [s.primary, s.fallback, !image && Deno.env.get("GROQ_API_KEY") ? s.groq : undefined]
    .filter((m): m is ModelRef => !!m && (!image || m.provider === "gemini"));
  let last: unknown;
  for (const m of chain) {
    try {
      const r = m.provider === "groq"
        ? await groqGenerate(m.model, system, user, schema, timeoutMs)
        : await geminiGenerate(m.model, system, user, schema, timeoutMs, image);
      await log({ provider: r.provider, model: r.model, ok: true, tokensIn: r.tokensIn, tokensOut: r.tokensOut });
      return r;
    } catch (e) {
      last = e;
      await log({ provider: m.provider, model: m.model, ok: false, error: String((e as Error).message ?? e) });
      // non-retryable Gemini errors (bad key, bad request) → still try next provider
    }
  }
  throw last ?? new Error("no_llm_available");
}

/** Batch embeddings (one HTTP call). Returns null on failure → caller skips vector dedupe. */
export async function embed(
  s: LlmSettings, texts: string[], log: UsageLogger,
): Promise<number[][] | null> {
  const key = Deno.env.get("GEMINI_API_KEY");
  if (!key || texts.length === 0) return null;
  const model = s.embedding.model;
  try {
    const res = await fetch(`${GEMINI}/models/${model}:batchEmbedContents`, {
      method: "POST",
      headers: { "Content-Type": "application/json", "x-goog-api-key": key },
      body: JSON.stringify({
        requests: texts.map((t) => ({
          model: `models/${model}`,
          content: { parts: [{ text: t.slice(0, 6000) }] },
          taskType: "SEMANTIC_SIMILARITY",
          outputDimensionality: s.embedding.dims,
        })),
      }),
      signal: AbortSignal.timeout(30_000),
    });
    if (!res.ok) throw new Error(`embed ${res.status}: ${(await res.text()).slice(0, 200)}`);
    const data = await res.json();
    const vecs: number[][] = data.embeddings.map((e: { values: number[] }) => normalize(e.values));
    await log({ provider: "gemini", model, ok: true });
    return vecs;
  } catch (e) {
    await log({ provider: "gemini", model, ok: false, error: String((e as Error).message ?? e) });
    return null;
  }
}

// Truncated (MRL) Gemini embeddings must be re-normalized for cosine.
function normalize(v: number[]): number[] {
  const n = Math.hypot(...v) || 1;
  return v.map((x) => +(x / n).toFixed(6));
}
