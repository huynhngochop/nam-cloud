// Tính năng TẠO ẢNH của Cổng AI (ai-gateway). Hiện có một: "hair-try" — Tóc Hợp thử kiểu/màu tóc như ảnh chụp thật.
//
// Khác các tính năng chữ (features.ts): trả { image: base64, format }, gọi model tạo ảnh của Gemini, không có Groq dự phòng.
// Model đổi được không cần deploy: core.settings('gateway').image_models (mảng ModelRef, thử lần lượt).
// Ảnh chỉ đi qua bộ nhớ: không ghi đĩa, không log nội dung ảnh hay prompt.

import type { InlineImage, ModelRef, UsageLogger } from "../_shared/llm.ts";

const GEMINI = "https://generativelanguage.googleapis.com/v1beta";

/** Dùng khi core.settings chưa khai image_models. */
export const DEFAULT_IMAGE_MODELS: ModelRef[] = [
  { provider: "gemini", model: "gemini-2.5-flash-image" },
  { provider: "gemini", model: "gemini-3.1-flash-image-preview" },
];

export type ImageFeature<I> = {
  app: string;
  maxBytes: number;
  validate: (p: unknown) => I | null;
  prompt: (i: I) => string;
  images: (i: I) => InlineImage[];
  /** Tỉ lệ khung ảnh trả về, ví dụ "1:1". */
  aspect?: (i: I) => string | undefined;
};

export type GenImage = { mime: string; data: string; model: string };

/** Model từ chối (an toàn, không trả ảnh). Không thử model khác, không trả 5xx (app không tự gọi lại). */
export class NoImageError extends Error {
  constructor(public reason: string) {
    super(`no_image: ${reason}`);
  }
}

async function geminiImage(
  model: string, prompt: string, images: InlineImage[], timeoutMs: number, aspect?: string,
): Promise<GenImage> {
  const key = Deno.env.get("GEMINI_API_KEY");
  if (!key) throw new Error("GEMINI_API_KEY missing");
  const res = await fetch(`${GEMINI}/models/${model}:generateContent`, {
    method: "POST",
    headers: { "Content-Type": "application/json", "x-goog-api-key": key },
    body: JSON.stringify({
      contents: [{
        role: "user",
        parts: [...images.map((i) => ({ inlineData: { mimeType: i.mime, data: i.data } })), { text: prompt }],
      }],
      generationConfig: {
        responseModalities: ["TEXT", "IMAGE"],
        ...(aspect ? { imageConfig: { aspectRatio: aspect } } : {}),
      },
    }),
    signal: AbortSignal.timeout(timeoutMs),
  });
  if (!res.ok) throw new Error(`gemini-image ${res.status}: ${(await res.text()).slice(0, 300)}`);
  const data = await res.json();
  if (data?.promptFeedback?.blockReason) throw new NoImageError(String(data.promptFeedback.blockReason));
  const cand = data?.candidates?.[0];
  const part = (cand?.content?.parts ?? []).find((p: { inlineData?: { data?: string } }) => p.inlineData?.data);
  if (!part) throw new NoImageError(String(cand?.finishReason ?? "no_image"));
  return { mime: part.inlineData.mimeType ?? "image/png", data: part.inlineData.data, model };
}

/** Thử lần lượt các model. Model từ chối (NoImageError) thì dừng ngay. */
export async function generateImage(
  models: ModelRef[], prompt: string, images: InlineImage[], log: UsageLogger, timeoutMs = 60_000, aspect?: string,
): Promise<GenImage> {
  let last: unknown;
  for (const m of models.filter((x) => x?.provider === "gemini" && x.model)) {
    try {
      const r = await geminiImage(m.model, prompt, images, timeoutMs, aspect);
      await log({ provider: "gemini", model: m.model, ok: true });
      return r;
    } catch (e) {
      last = e;
      await log({ provider: "gemini", model: m.model, ok: false, error: String((e as Error).message ?? e).slice(0, 300) });
      if (e instanceof NoImageError) throw e;
    }
  }
  throw last ?? new Error("no_image_model");
}

// ---------- Tóc Hợp: thử tóc như thật ----------
// App gửi: ảnh vuông quanh mặt (JPEG ≤ 1024 px), ảnh mẫu kiểu tóc (đầu mẫu 3D, WebP/PNG nhỏ), mô tả kiểu bằng tiếng Anh,
// màu tóc. Xem nam-app: apps/hair-style/src/ai.ts.

type HairLength = "n" | "v" | "d";
type HairIn = {
  image: string;
  ref: InlineImage | null;
  style: { desc: string; gender: "m" | "f"; length: HairLength } | null;
  color: { name: string; hex: string; strength: number } | null;
  /** Khung ảnh app gửi: vuông, hoặc dọc 3:4 cho kiểu tóc vừa và dài. */
  aspect: "1:1" | "3:4";
};

const obj = (p: unknown) => (p && typeof p === "object" && !Array.isArray(p) ? p as Record<string, unknown> : null);
const b64 = (v: unknown) => (typeof v === "string" ? v.replace(/[^A-Za-z0-9+/=]/g, "") : "");
// Mô tả kiểu và tên màu chỉ giữ chữ, số và dấu câu thường: không cho chèn câu lệnh lạ vào prompt.
const words = (v: unknown, max: number) =>
  typeof v === "string" ? v.replace(/[^\p{L}\p{N} ,.'()/&-]/gu, " ").replace(/\s+/g, " ").trim().slice(0, max) : "";

const LENGTH_EN = { n: "short", v: "medium length (chin to shoulder)", d: "long (below the shoulders)" } as const;

function refImage(v: unknown): InlineImage | null {
  const o = obj(v);
  if (!o) return null;
  const mime = o.mime === "image/png" || o.mime === "image/webp" || o.mime === "image/jpeg" ? o.mime : null;
  const data = b64(o.data);
  return mime && data.length > 100 && data.length <= 160_000 ? { mime, data } : null;
}

const hairTry: ImageFeature<HairIn> = {
  app: "tochop",
  maxBytes: 1_600_000,
  aspect: (i) => i.aspect,
  validate: (p) => {
    const o = obj(p);
    if (!o) return null;
    const image = b64(o.image);
    // JPEG base64 bắt đầu bằng "/9j/"; ≤ ~1 MB ảnh.
    if (!image.startsWith("/9j/") || image.length < 2000 || image.length > 1_400_000) return null;
    const so = obj(o.style);
    const desc = words(so?.desc, 240);
    const length: HairLength = so?.length === "n" || so?.length === "d" ? so.length : "v";
    const style: HairIn["style"] = so && desc ? { desc, gender: so.gender === "m" ? "m" : "f", length } : null;
    const co = obj(o.color);
    const hex = typeof co?.hex === "string" && /^#[0-9a-fA-F]{6}$/.test(co.hex) ? co.hex : "";
    const color = co && hex
      ? { name: words(co.name, 40), hex, strength: Math.max(0.2, Math.min(1, Number(co.strength) || 0.8)) }
      : null;
    if (!style && !color) return null;
    const aspect = o.aspect === "3:4" ? "3:4" : "1:1";
    return { image, ref: style ? refImage(o.ref) : null, style, color, aspect };
  },
  images: (i) => [{ mime: "image/jpeg", data: i.image }, ...(i.ref ? [i.ref] : [])],
  prompt: (i) => {
    const lines = [
      "Edit the FIRST image. It is a real photo of a person. Change ONLY the hair.",
    ];
    if (i.style) {
      lines.push(
        `New haircut: ${i.style.desc}. Overall length: ${LENGTH_EN[i.style.length]}. ` +
          `A ${i.style.gender === "m" ? "men's" : "women's"} hairstyle, as a professional salon would cut and style it.`,
      );
      if (i.ref) {
        lines.push(
          "The SECOND image is a simple 3D mannequin render of the target haircut seen from the front. " +
            "Copy its cut, length, volume, parting and fringe. Do NOT copy the mannequin's face, skin, hair color or 3D look.",
        );
      }
      lines.push(
        "Remove any of the old hair that the new cut would not cover (for example long hair on the shoulders " +
          "when the new cut is short) and fill those areas with the person's real neck, ears, clothing and background.",
      );
    } else {
      lines.push("Keep the current haircut exactly as it is: same shape, length and parting. Only recolor the hair.");
    }
    if (i.color) {
      lines.push(
        `Hair color: ${i.color.name ? `${i.color.name}, ` : ""}close to ${i.color.hex}, at about ` +
          `${Math.round(i.color.strength * 100)}% intensity, like a real salon dye job with natural multi-tonal strands ` +
          "and slightly darker roots.",
      );
    } else {
      lines.push("Keep the person's current natural hair color.");
    }
    lines.push(
      "Keep everything else identical: the same person and identity, face shape, eyes, eyebrows, nose, mouth, " +
        "expression, skin texture, makeup, ears, jewelry, glasses, clothing, background, framing, camera angle and lighting.",
      "The hair must look like real photographed hair: individual strands, a natural hairline and parting, " +
        "realistic shine and shadows that match the photo's light, and the same sharpness, noise and color grading " +
        "as the original photo. No text, no watermark, no border.",
      `Return only the edited photo with exactly the same framing and ${i.aspect === "3:4" ? "3:4 portrait" : "square"} aspect ratio.`,
    );
    return lines.join("\n");
  },
};

// deno-lint-ignore no-explicit-any
export const IMAGE_FEATURES: Record<string, ImageFeature<any>> = {
  "hair-try": hairTry,
};
