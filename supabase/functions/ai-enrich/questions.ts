// Questions users sent from the apps ("Gửi câu hỏi"):
//  1) embed new questions → group them (or match already-published content)
//  2) answer the most-asked open groups with the app's *_answer prompt
//  3) re-queue while work remains (each run stays well under the time limit)
import type { SupabaseClient } from "npm:@supabase/supabase-js@2";
import { embed, generateJson, type LlmSettings, type UsageLogger } from "../_shared/llm.ts";
import { fill } from "../_shared/util.ts";

const ANSWERS_PER_RUN = 2;
const MAX_ROUNDS = 25;

type Group = { id: string; canonical: string; samples: string[]; ask_count: number };

export async function runQuestions(db: SupabaseClient, app: string, round: number) {
  const { data: ctx, error } = await db.rpc("nc_ai_prompt", { p_key: `${app}_answer` });
  if (error || !ctx) throw new Error(`prompt ${app}_answer: ${error?.message ?? "missing"}`);
  const { prompt, llm } = ctx as {
    prompt: { system: string; template: string; schema: unknown; version: number };
    llm: LlmSettings;
  };
  const log: UsageLogger = async (u) => {
    await db.rpc("nc_ai_log", {
      p_app: app, p_provider: u.provider, p_model: u.model,
      p_purpose: u.model.includes("embedding") ? "embed" : "answer",
      p_in: u.tokensIn ?? null, p_out: u.tokensOut ?? null, p_ok: u.ok, p_error: u.error ?? null,
    });
  };

  // 1) group new questions
  const { data: pending } = await db.rpc("nc_q_pending", { p_app: app, p_n: 40 });
  let grouped: unknown = null;
  const list = (pending ?? []) as { id: string; text: string }[];
  if (list.length) {
    const vecs = await embed(llm, list.map((q) => q.text), log);
    if (!vecs) throw new Error("embed_failed");
    const { data, error: gErr } = await db.rpc("nc_q_group", {
      p_app: app, p_items: list.map((q, i) => ({ id: q.id, embedding: vecs[i] })),
    });
    if (gErr) throw new Error(`group: ${gErr.message}`);
    grouped = data;
  }

  // 2) answer the most-asked open groups
  const { data: groups } = await db.rpc("nc_q_open_groups", { p_app: app, p_n: ANSWERS_PER_RUN });
  let answered = 0, rejected = 0;
  for (const g of (groups ?? []) as Group[]) {
    const user = fill(prompt.template, {
      question: g.canonical,
      count: String(g.ask_count),
      samples: g.samples.filter((s) => s !== g.canonical).map((s) => `- ${s}`).join("\n") || "(không có)",
    });
    const gen = await generateJson(llm, prompt.system, user, prompt.schema, log);
    const out = gen.json as Record<string, unknown>;
    const item = out?.answerable === true ? toItem(app, g, out) : null;

    if (!item) {
      await db.rpc("nc_q_resolve", {
        p_group: g.id, p_model: gen.model, p_item: null,
        p_reason: String(out?.reason ?? "Không trả lời được câu này").slice(0, 300),
      });
      rejected++;
      continue;
    }
    const vec = await embed(llm, [`${item.title}\n${(item.body as { summary: string }).summary}`], log);
    const { error: rErr } = await db.rpc("nc_q_resolve", {
      p_group: g.id, p_model: `${gen.provider}/${gen.model}`,
      p_item: { ...item, ...(vec ? { embedding: vec[0] } : {}) },
    });
    if (rErr) throw new Error(`resolve: ${rErr.message}`);
    answered++;
  }

  // 3) more work left? queue the next round
  const { data: more } = await db.rpc("nc_q_open_groups", { p_app: app, p_n: 1 });
  const { data: morePending } = await db.rpc("nc_q_pending", { p_app: app, p_n: 1 });
  const again = ((more ?? []).length > 0 || (morePending ?? []).length > 0) && round < MAX_ROUNDS;
  if (again) await db.rpc("nc_ai_enqueue", { p_message: { kind: "questions", app_id: app, round: round + 1 } });

  return { grouped, answered, rejected, again };
}

// ---------- validation ----------
const str = (v: unknown, max: number) =>
  typeof v === "string" ? v.replace(/\s+/g, " ").trim().slice(0, max) : "";
const strs = (v: unknown, n: number, max: number) =>
  Array.isArray(v) ? v.map((x) => str(x, max)).filter(Boolean).slice(0, n) : [];

const CATS = new Set(["kitchen", "home", "laundry", "plants", "saving", "repair", "devices", "safety", "pets"]);

function toItem(app: string, g: Group, o: Record<string, unknown>) {
  const title = str(o.title, 120);
  const summary = str(o.summary, 500);
  const question = str(o.question, 200) || g.canonical;
  if (title.length < 6 || summary.length < 20) return null;
  const alt = [...new Set([...strs(o.alt, 5, 200), ...g.samples.map((s) => str(s, 200))])]
    .filter((s) => s && s !== question).slice(0, 8);
  const tags = strs(o.tags, 5, 30).map((t) => t.toLowerCase());

  if (app === "meonha") {
    const steps = strs(o.steps, 8, 400);
    if (steps.length < 2) return null;
    const category = typeof o.category === "string" && CATS.has(o.category) ? o.category : "home";
    return {
      title, tags,
      body: {
        question, alt, summary, steps, category,
        materials: strs(o.materials, 10, 80), warnings: strs(o.warnings, 4, 300),
      },
    };
  }
  const sections = Array.isArray(o.sections)
    ? (o.sections as Record<string, unknown>[])
      .map((s) => ({ heading: str(s?.heading, 100), text: str(s?.text, 1200) }))
      .filter((s) => s.heading && s.text.length >= 20).slice(0, 4)
    : [];
  return { title, tags, body: { question, alt, summary, sections, notes: strs(o.notes, 5, 300) } };
}
