// One entry per callAi() feature used by the apps. Each: validate input → prompt → schema → clean output.
// Output shapes match exactly what the app code expects (see nam-app: meo-nha/src/lib/ask.ts,
// hen-dep/src/promo.ts + priceBoard.ts, vi-gon/src/ask.ts + summary.ts). Apps re-check outputs too.

import type { InlineImage } from "../_shared/llm.ts";

type Feature<I> = {
  app: string;
  system: string;
  user: (i: I) => string;
  schema: unknown;
  validate: (p: unknown) => I | null;
  clean: (o: unknown, i: I) => unknown | null;
  /** Giới hạn kích thước yêu cầu (mặc định 16 KB). */
  maxBytes?: number;
  /** Ảnh gửi kèm cho model (chỉ Gemini). */
  image?: (i: I) => InlineImage | undefined;
};

const obj = (p: unknown) => (p && typeof p === "object" && !Array.isArray(p) ? p as Record<string, unknown> : null);
const s = (v: unknown, max: number) => (typeof v === "string" ? v.replace(/\s+/g, " ").trim().slice(0, max) : "");
const arr = (v: unknown) => (Array.isArray(v) ? v : []);

// ---------- Mẹo Nhà: answer only from the tips the app sent ----------
type AskIn = { question: string; tips: { id: string; title: string; steps: string[]; safety: string[] }[] };
const ask: Feature<AskIn> = {
  app: "meonha",
  system: `Bạn là trợ lý app "Mẹo Nhà". CHỈ trả lời dựa trên các mẹo được cung cấp, không thêm cách làm ngoài mẹo.
Trả lời tiếng Việt, ngắn, thực tế. Nếu không mẹo nào thật sự trả lời được câu hỏi: confidence < 0.5.
Không trộn hoá chất tẩy rửa. Không hướng dẫn sửa điện/gas. Chỉ trả về JSON.`,
  user: (i) => `Câu hỏi: ${i.question}\n\nCác mẹo:\n` +
    i.tips.map((t) => `[${t.id}] ${t.title}\n- ${t.steps.join("\n- ")}` +
      (t.safety.length ? `\nAn toàn: ${t.safety.join("; ")}` : "")).join("\n\n") +
    `\n\nTrả về: answer (1–2 câu), steps (2–5 bước, rút từ mẹo), sourceTipIds (id mẹo đã dùng), confidence (0–1).`,
  schema: {
    type: "object",
    properties: {
      answer: { type: "string" }, steps: { type: "array", items: { type: "string" } },
      sourceTipIds: { type: "array", items: { type: "string" } }, confidence: { type: "number" },
    },
    required: ["answer", "steps", "sourceTipIds", "confidence"],
  },
  validate: (p) => {
    const o = obj(p); if (!o) return null;
    const question = s(o.question, 300);
    const tips = arr(o.tips).slice(0, 5).map((t) => {
      const x = obj(t) ?? {};
      return {
        id: s(x.id, 40), title: s(x.title, 160),
        steps: arr(x.steps).map((v) => s(v, 400)).filter(Boolean).slice(0, 8),
        safety: arr(x.safety).map((v) => s(v, 300)).filter(Boolean).slice(0, 4),
      };
    }).filter((t) => t.id && t.title);
    return question.length >= 3 && tips.length ? { question, tips } : null;
  },
  clean: (o, i) => {
    const x = obj(o); if (!x) return null;
    const ids = new Set(i.tips.map((t) => t.id));
    return {
      answer: s(x.answer, 500),
      steps: arr(x.steps).map((v) => s(v, 300)).filter(Boolean).slice(0, 5),
      sourceTipIds: arr(x.sourceTipIds).map((v) => s(v, 40)).filter((v) => ids.has(v)),
      confidence: Math.max(0, Math.min(1, Number(x.confidence) || 0)),
    };
  },
};

// ---------- Hẹn Đẹp: promo message variants ----------
type PromoIn = { goal: string; tone: string; offer: number; timeWindow: string; shop: string; link: string };
const promo: Feature<PromoIn> = {
  app: "hendep",
  system: `Bạn viết tin nhắn ưu đãi ngắn cho tiệm làm đẹp ở Việt Nam (gửi qua Zalo/SMS).
Mỗi tin ≤ 160 ký tự, tự nhiên, lịch sự, không viết hoa toàn bộ, không quá 1 emoji, không hứa điều tiệm không nói.
BẮT BUỘC mỗi tin chứa nguyên văn link và đúng con số % ưu đãi được cho. Chỉ trả về JSON.`,
  user: (i) => `Tiệm: ${i.shop}\nMục tiêu: ${i.goal}\nGiọng: ${i.tone}\nƯu đãi: ${i.offer}%\nThời gian: ${i.timeWindow}\nLink: ${i.link}\nViết 3 tin khác nhau.`,
  schema: { type: "object", properties: { variants: { type: "array", items: { type: "string" } } }, required: ["variants"] },
  validate: (p) => {
    const o = obj(p); if (!o) return null;
    const offer = Math.round(Number(o.offer));
    const i = {
      goal: s(o.goal, 40), tone: s(o.tone, 40), offer, timeWindow: s(o.timeWindow, 60),
      shop: s(o.shop, 80), link: s(o.link, 120),
    };
    return i.shop && i.link && offer > 0 && offer <= 90 ? i : null;
  },
  clean: (o, i) => {
    const v = arr(obj(o)?.variants).map((x) => s(x, 200))
      .filter((x) => x.includes(i.link) && x.includes(`${i.offer}%`));
    return v.length ? { variants: v.slice(0, 3) } : null;
  },
};

// ---------- Hẹn Đẹp: split a price board into services ----------
type PriceIn = { text: string };
const GROUPS = ["Tóc", "Gội dưỡng", "Nail", "Da mặt", "Spa", "Mi", "Trang điểm", "Khác"];
const priceBoard: Feature<PriceIn> = {
  app: "hendep",
  system: `Bạn tách bảng giá tiệm làm đẹp (chữ đọc từ ảnh, có thể lỗi chính tả) thành danh sách dịch vụ.
Giá là số VND (ví dụ "150k" = 150000, "1tr2" = 1200000); không rõ thì null.
durationMin: lấy nếu có ghi; không có thì ước lượng hợp lý và durationGuessed = true.
group: một trong ${GROUPS.join(", ")}. Bỏ dòng không phải dịch vụ (địa chỉ, số điện thoại, khẩu hiệu). Chỉ trả về JSON.`,
  user: (i) => `Bảng giá:\n${i.text}`,
  schema: {
    type: "object",
    properties: {
      services: {
        type: "array",
        items: {
          type: "object",
          properties: {
            name: { type: "string" }, price: { type: "number", nullable: true },
            durationMin: { type: "integer" }, durationGuessed: { type: "boolean" },
            group: { type: "string", enum: GROUPS },
          },
          required: ["name", "durationMin", "durationGuessed", "group"],
        },
      },
    },
    required: ["services"],
  },
  validate: (p) => {
    const text = s(obj(p)?.text, 6000);
    return text.length >= 4 ? { text } : null;
  },
  clean: (o) => {
    const services = arr(obj(o)?.services).map((x) => {
      const r = obj(x) ?? {};
      const price = Number(r.price);
      const dur = Math.round(Number(r.durationMin));
      return {
        name: s(r.name, 80),
        price: Number.isFinite(price) && price > 0 && price < 100_000_000 ? Math.round(price) : null,
        durationMin: dur >= 5 && dur <= 600 ? dur : 45,
        durationGuessed: r.durationGuessed !== false,
        group: GROUPS.includes(String(r.group)) ? String(r.group) : "Khác",
      };
    }).filter((x) => x.name.length >= 2).slice(0, 40);
    return services.length ? { services } : null;
  },
};

// ---------- Ví Gọn: understand a finance question (no amounts are sent) ----------
type IntentIn = { question: string; categories: { id: string; name: string }[]; funds: { id: string; name: string }[] };
const METRICS = ["sum", "count", "top", "change", "average", "fund_eta", "left"];
const financeIntent: Feature<IntentIn> = {
  app: "vigon",
  system: `Bạn phân tích câu hỏi về chi tiêu cá nhân thành ý định có cấu trúc. Không tính toán, không bịa số.
metric: sum (tổng), count (số lần), top (khoản lớn nhất), change (so với kỳ trước), average (trung bình),
fund_eta (bao lâu đủ quỹ), left (còn được chi). kind: expense hoặc income.
period: this_month, last_month, this_week, today, yesterday, this_year, hoặc month_N (N = 1..12).
categoryId / fundId: chỉ chọn id trong danh sách, không có thì null. Chỉ trả về JSON.`,
  user: (i) => `Câu hỏi: ${i.question}\nDanh mục: ${JSON.stringify(i.categories)}\nQuỹ: ${JSON.stringify(i.funds)}`,
  schema: {
    type: "object",
    properties: {
      metric: { type: "string", enum: METRICS }, kind: { type: "string", enum: ["expense", "income"] },
      categoryId: { type: "string", nullable: true }, period: { type: "string" }, fundId: { type: "string", nullable: true },
    },
    required: ["metric", "kind", "period"],
  },
  validate: (p) => {
    const o = obj(p); if (!o) return null;
    const pick = (v: unknown) => arr(v).slice(0, 40).map((x) => {
      const r = obj(x) ?? {}; return { id: s(r.id, 40), name: s(r.name, 60) };
    }).filter((x) => x.id);
    const question = s(o.question, 200);
    return question.length >= 3 ? { question, categories: pick(o.categories), funds: pick(o.funds) } : null;
  },
  clean: (o, i) => {
    const x = obj(o); if (!x || !METRICS.includes(String(x.metric))) return null;
    return {
      metric: x.metric, kind: x.kind === "income" ? "income" : "expense",
      categoryId: i.categories.some((c) => c.id === x.categoryId) ? x.categoryId : null,
      period: /^(this_month|last_month|this_week|today|yesterday|this_year|month_\d{1,2})$/.test(String(x.period))
        ? x.period : "this_month",
      fundId: i.funds.some((f) => f.id === x.fundId) ? x.fundId : null,
    };
  },
};

// ---------- Ví Gọn: month summary insights from rounded totals only ----------
type SumIn = { period: string; totals: Record<string, number>; categories: { name: string; total: number }[] };
const financeSummary: Feature<SumIn> = {
  app: "vigon",
  system: `Bạn viết nhận xét chi tiêu tháng cho người Việt từ số tổng đã làm tròn. Giọng thân thiện, không phán xét,
không khuyên đầu tư/vay. Chỉ dùng số được cho, không bịa số. Mỗi nhận xét ≤ 140 ký tự. Chỉ trả về JSON.`,
  user: (i) => `Kỳ: ${i.period}\nTổng: ${JSON.stringify(i.totals)}\nTheo danh mục: ${JSON.stringify(i.categories)}\nViết 2–4 insights và 1 suggestion.`,
  schema: {
    type: "object",
    properties: { insights: { type: "array", items: { type: "string" } }, suggestion: { type: "string" } },
    required: ["insights"],
  },
  validate: (p) => {
    const o = obj(p); if (!o) return null;
    const t = obj(o.totals) ?? {};
    const totals = Object.fromEntries(Object.entries(t).slice(0, 6).map(([k, v]) => [s(k, 20), Math.round(Number(v) || 0)]));
    const categories = arr(o.categories).slice(0, 8).map((x) => {
      const r = obj(x) ?? {}; return { name: s(r.name, 40), total: Math.round(Number(r.total) || 0) };
    }).filter((x) => x.name);
    return { period: s(o.period, 40), totals, categories };
  },
  clean: (o) => {
    const x = obj(o); if (!x) return null;
    const insights = arr(x.insights).map((v) => s(v, 160)).filter(Boolean).slice(0, 4);
    return insights.length ? { insights, suggestion: s(x.suggestion, 200) || undefined } : null;
  },
};

// ---------- Mắt Nhà: rewrite the overnight camera summary from event stats only (no images/video) ----------
type DigestIn = { draft: string; counts: Record<string, number>; events: { at: string; kind: string; camera: string }[] };
const KINDS = ["person", "vehicle", "package", "animal", "motion", "sound", "tamper", "offline", "online", "line"];
const mnDigest: Feature<DigestIn> = {
  app: "matnha",
  system: `Bạn viết tóm tắt ngắn buổi sáng cho app camera gia đình "Mắt Nhà".
CHỈ dùng số liệu và sự kiện được cung cấp, không đoán thêm người là ai, không suy diễn nguy hiểm.
Tiếng Việt tự nhiên, ấm áp, 1–3 câu, tối đa 300 ký tự, không emoji. Chỉ trả về JSON.`,
  user: (i) =>
    [
      `Bản nháp: ${i.draft}`,
      `Đếm: ${JSON.stringify(i.counts)}`,
      "Sự kiện chính:",
      ...i.events.map((e) => `- ${e.at} ${e.kind} ở ${e.camera}`),
      "Viết lại bản nháp cho tự nhiên hơn, giữ đúng số liệu.",
    ].join("\n"),
  schema: { type: "object", properties: { text: { type: "string" } }, required: ["text"] },
  validate: (p) => {
    const o = obj(p); if (!o) return null;
    const draft = s(o.draft, 600);
    const c = obj(o.counts) ?? {};
    const counts: Record<string, number> = {};
    for (const k of KINDS) if (Number.isFinite(Number(c[k]))) counts[k] = Math.max(0, Math.min(9999, Math.round(Number(c[k]))));
    const events = arr(o.events).slice(0, 6).map((e) => {
      const x = obj(e) ?? {};
      return { at: s(x.at, 5), kind: KINDS.includes(String(x.kind)) ? String(x.kind) : "", camera: s(x.camera, 40) };
    }).filter((e) => e.kind && /^[0-9]{2}:[0-9]{2}$/.test(e.at));
    return draft.length >= 5 ? { draft, counts, events } : null;
  },
  clean: (o) => {
    const x = obj(o); if (!x) return null;
    const text = s(x.text, 300);
    return text.length >= 10 ? { text } : null;
  },
};

// ---------- Mắt Nhà: label one small event snapshot (JPEG). Image is not stored anywhere. ----------
type LabelIn = { image: string };
const LABEL_KINDS = ["person", "vehicle", "package", "animal", "none"];
const mnLabel: Feature<LabelIn> = {
  app: "matnha",
  system: `Bạn xem MỘT ảnh chụp từ camera an ninh gia đình và gắn nhãn ngắn.
Chỉ mô tả cái thấy được: người (người lớn, trẻ em, shipper mặc đồng phục giao hàng), xe máy, ô tô, gói hàng, chó, mèo.
KHÔNG đoán danh tính, tuổi chính xác, dân tộc, cảm xúc hay ý định của người trong ảnh. Không thấy gì rõ: kind = none.
Nhãn tiếng Việt, tối đa 6 từ, ví dụ "Shipper giao hàng", "Người đứng trước cổng", "Xe máy vào sân". Chỉ trả về JSON.`,
  user: () => "Gắn nhãn ảnh này: kind (person | vehicle | package | animal | none) và label.",
  schema: {
    type: "object",
    properties: { kind: { type: "string", enum: LABEL_KINDS }, label: { type: "string" } },
    required: ["kind", "label"],
  },
  maxBytes: 450_000,
  image: (i) => ({ mime: "image/jpeg", data: i.image }),
  validate: (p) => {
    const o = obj(p); if (!o || typeof o.image !== "string") return null;
    const image = o.image.replace(/[^A-Za-z0-9+/=]/g, "");
    // JPEG base64 luôn bắt đầu bằng "/9j/"; giới hạn ~320 KB ảnh.
    return image.startsWith("/9j/") && image.length > 400 && image.length <= 440_000 ? { image } : null;
  },
  clean: (o) => {
    const x = obj(o); if (!x) return null;
    const kind = LABEL_KINDS.includes(String(x.kind)) ? String(x.kind) : "none";
    const label = s(x.label, 40);
    return { kind, label: kind === "none" ? "" : label };
  },
};

// deno-lint-ignore no-explicit-any
export const FEATURES: Record<string, Feature<any>> = {
  "mn-digest": mnDigest,
  "mn-label": mnLabel,
  ask, promo, "price-board": priceBoard, "finance-intent": financeIntent, "finance-summary": financeSummary,
};
