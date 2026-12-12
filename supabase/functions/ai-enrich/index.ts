// ai-enrich — queue worker. Triggered by pg_cron (private.kick) only when
// pgmq 'ai_jobs' has messages. Each message = one topic run:
// context → LLM (JSON schema) → validate → embed → dedupe+insert → ack.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { admin, assertCron, fill, json } from "../_shared/util.ts";
import { embed, generateJson, type LlmSettings, type UsageLogger } from "../_shared/llm.ts";
import { runQuestions } from "./questions.ts";

// Newer releases of edge-runtime.d.ts no longer declare this global for `deno check`.
declare const EdgeRuntime: { waitUntil(p: Promise<unknown>): void };

type Job = {
  msg_id: number;
  read_ct: number;
  message: { topic_id?: number; kind?: "questions"; app_id?: string; round?: number };
};
type Item = Record<string, unknown> & { title: string; summary: string; tags?: string[] };

const db = admin();

Deno.serve(async (req) => {
  const denied = await assertCron(req, db);
  if (denied) return denied;

  const { data: jobs, error } = await db.rpc("nc_ai_read", { p_n: 1, p_vt: 300 });
  if (error) return json({ error: error.message }, 500);
  if (!jobs?.length) return json({ ok: true, jobs: 0 });

  // Respond to pg_net right away; keep working in the background.
  EdgeRuntime.waitUntil(runAll(jobs as Job[]));
  return json({ ok: true, accepted: jobs.length }, 202);
});

async function runAll(jobs: Job[]) {
  for (const job of jobs) {
    try {
      const r = job.message.kind === "questions"
        ? await runQuestions(db, job.message.app_id!, job.message.round ?? 1)
        : await runJob(job);
      await db.rpc("nc_ai_ack", { p_msg_id: job.msg_id });
      console.log(JSON.stringify({ msg: "job_done", job: job.message, ...r }));
    } catch (e) {
      console.error(JSON.stringify({ msg: "job_failed", job: job.message, error: String(e) }));
      await db.rpc("nc_ai_fail", { p_msg_id: job.msg_id, p_read_ct: job.read_ct });
    }
  }
}

async function runJob(job: Job) {
  const { data: ctx, error } = await db.rpc("nc_ai_context", { p_topic_id: job.message.topic_id! });
  if (error || !ctx) throw new Error(`context: ${error?.message ?? "missing topic"}`);

  const { topic, prompt, llm, avoid } = ctx as {
    topic: { id: number; app_id: string; topic: string; brief: string; per_run: number };
    prompt: { system: string; template: string; schema: unknown };
    llm: LlmSettings; avoid: string[];
  };

  const log: UsageLogger = async (u) => {
    await db.rpc("nc_ai_log", {
      p_app: topic.app_id, p_provider: u.provider, p_model: u.model,
      p_purpose: u.model.includes("embedding") ? "embed" : "generate",
      p_in: u.tokensIn ?? null, p_out: u.tokensOut ?? null, p_ok: u.ok, p_error: u.error ?? null,
    });
  };

  const user = fill(prompt.template, {
    topic: topic.topic, brief: topic.brief, count: String(topic.per_run),
    avoid: avoid.length ? avoid.map((t) => `- ${t}`).join("\n") : "(chưa có)",
  });

  const gen = await generateJson(llm, prompt.system, user, prompt.schema, log);
  const raw = (gen.json as { items?: unknown[] })?.items ?? [];
  const items = raw.map(clean).filter((x): x is Item => x !== null).slice(0, topic.per_run);
  if (!items.length) throw new Error("no_valid_items");

  const vecs = await embed(llm, items.map((i) => `${i.title}\n${i.summary}`), log);

  const payload = items.map((it, idx) => {
    const { title, tags, ...body } = it;
    return { title, tags: tags ?? [], body, ...(vecs ? { embedding: vecs[idx] } : {}) };
  });

  const { data: res, error: insErr } = await db.rpc("nc_ai_insert", {
    p_topic_id: topic.id, p_model: `${gen.provider}/${gen.model}`, p_items: payload,
  });
  if (insErr) throw new Error(`insert: ${insErr.message}`);
  return res as { inserted: number; duplicates: number };
}

// ---------- validation / normalisation ----------
const str = (v: unknown, max: number) =>
  typeof v === "string" ? v.replace(/\s+/g, " ").trim().slice(0, max) : "";
const strs = (v: unknown, maxItems: number, maxLen: number) =>
  Array.isArray(v) ? v.map((x) => str(x, maxLen)).filter(Boolean).slice(0, maxItems) : [];

function clean(x: unknown): Item | null {
  if (!x || typeof x !== "object") return null;
  const o = x as Record<string, unknown>;
  const title = str(o.title, 120);
  const summary = str(o.summary, 400);
  if (title.length < 6 || summary.length < 20) return null;

  const out: Item = {
    title, summary,
    tags: strs(o.tags, 5, 30).map((t) => t.toLowerCase()),
  };
  if (Array.isArray(o.steps)) {                       // meonha_tip
    out.steps = strs(o.steps, 8, 400);
    if ((out.steps as string[]).length < 2) return null;
    out.materials = strs(o.materials, 10, 80);
    out.warnings = strs(o.warnings, 4, 300);
  }
  if (Array.isArray(o.sections)) {                    // thanhtam_guide
    out.sections = (o.sections as Record<string, unknown>[])
      .map((s) => ({ heading: str(s?.heading, 100), text: str(s?.text, 1200) }))
      .filter((s) => s.heading && s.text.length >= 20).slice(0, 6);
    if ((out.sections as unknown[]).length < 2) return null;
    out.notes = strs(o.notes, 5, 300);
  }
  return out;
}
