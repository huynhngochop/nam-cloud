#!/usr/bin/env node
// Khóa cứng băng thông Storage của cả tổ chức Supabase (chủ app 27/12/2026): giữ dưới EGRESS_LIMIT_GB (4,9 GB)
// mỗi tháng tính phí. Chạy mỗi giờ trong .github/workflows/egress-guard.yml.
//
// Đo: Supabase không có API đọc số Usage, nên mỗi giờ cộng content_length của mọi lượt GET Storage (cả HIT lẫn
// MISS, nên luôn bằng hoặc cao hơn số "cached egress" thật) trong log API Gateway của mọi dự án trong tổ chức.
// Log gói Free chỉ giữ ~24 giờ: lượt chạy bị lỡ quá 24 giờ thì phần đó không đo được (ghi cảnh báo).
// Điểm xuất phát: số cached egress trên trang Usage, nhập một lần khi chạy tay (baseline_gb + cycle_day).
//
// Khi chạm hạn: chuyển mọi kho Storage công khai sang riêng tư (app và CI không tải được nữa), mở issue báo chủ app.
// Đầu tháng tính phí sau: tự mở lại đúng các kho đã khóa, đặt bộ đếm về 0, đóng issue.
// Trạng thái lưu ở core.settings key 'egress_guard' của dự án PROJECT_REF.
import { appendFileSync } from 'node:fs';

const API = 'https://api.supabase.com/v1';
const TOKEN = need('SUPABASE_ACCESS_TOKEN');
const REF = need('PROJECT_REF');
const ORG = process.env.ORG_ID || '';
const LIMIT = Number(process.env.EGRESS_LIMIT_GB || '4.9') * 1e9; // GB của Supabase = 10^9 byte (chặt hơn GiB)
const WARN = Number(process.env.EGRESS_WARN_GB || '3.9') * 1e9;
let DRY = false;
const GH = { token: process.env.GITHUB_TOKEN || '', repo: process.env.GITHUB_REPOSITORY || '' };
const HOUR = 3600_000;

function need(k) {
  const v = process.env[k];
  if (!v) {
    console.log(`::error title=egress-guard::thiếu ${k}`);
    process.exit(1);
  }
  return v;
}
const gb = (b) => (b / 1e9).toFixed(2);
const summary = (s) => process.env.GITHUB_STEP_SUMMARY && appendFileSync(process.env.GITHUB_STEP_SUMMARY, s + '\n');

async function api(path, init = {}) {
  const r = await fetch(API + path, {
    ...init,
    headers: { Authorization: `Bearer ${TOKEN}`, 'Content-Type': 'application/json', ...(init.headers || {}) },
    signal: AbortSignal.timeout(60_000),
  });
  const text = await r.text();
  if (!r.ok) throw new Error(`${init.method || 'GET'} ${path}: HTTP ${r.status} ${text.slice(0, 300)}`);
  return text ? JSON.parse(text) : null;
}
const sql = (ref, query) => api(`/projects/${ref}/database/query`, { method: 'POST', body: JSON.stringify({ query }) });
const lit = (v) => `$j$${JSON.stringify(v)}$j$::jsonb`;

async function gh(path, init = {}) {
  if (!GH.token || !GH.repo) return null;
  const r = await fetch(`https://api.github.com/repos/${GH.repo}${path}`, {
    ...init,
    headers: { Authorization: `Bearer ${GH.token}`, Accept: 'application/vnd.github+json', ...(init.headers || {}) },
  });
  if (!r.ok) {
    console.log(`::warning title=egress-guard::GitHub ${path}: HTTP ${r.status}`);
    return null;
  }
  return r.json();
}
const issue = (title, body) => gh('/issues', { method: 'POST', body: JSON.stringify({ title, body }) });
const closeIssue = async (n, body) => {
  if (!n) return;
  await gh(`/issues/${n}/comments`, { method: 'POST', body: JSON.stringify({ body }) });
  await gh(`/issues/${n}`, { method: 'PATCH', body: JSON.stringify({ state: 'closed' }) });
};

/** Ngày bắt đầu tháng tính phí gần nhất (UTC) với ngày `day` trong tháng. */
export function cycleStart(now, day) {
  const at = (y, m) => {
    const last = new Date(Date.UTC(y, m + 1, 0)).getUTCDate();
    return new Date(Date.UTC(y, m, Math.min(day, last)));
  };
  const y = now.getUTCFullYear();
  const m = now.getUTCMonth();
  const here = at(y, m);
  return here <= now ? here : at(y, m - 1);
}
export function nextCycle(start, day) {
  const last = new Date(Date.UTC(start.getUTCFullYear(), start.getUTCMonth() + 2, 0)).getUTCDate();
  return new Date(Date.UTC(start.getUTCFullYear(), start.getUTCMonth() + 1, Math.min(day, last)));
}
const vnDate = (d) => d.toLocaleDateString('vi-VN', { timeZone: 'Asia/Ho_Chi_Minh' });

async function orgProjects() {
  const all = await api('/projects');
  const mine = all.find((p) => p.ref === REF || p.id === REF);
  const org = ORG || mine?.organization_id;
  return all.filter((p) => p.organization_id === org && p.status !== 'INACTIVE').map((p) => p.ref || p.id);
}

/** Byte Storage trả về trong [start, end) của một dự án, theo log API Gateway. */
async function storageBytes(ref, start, end) {
  const q = `select sum(toInt64OrZero(log_attributes['response.headers.content_length'])) as bytes, count() as n
from logs where source = 'edge_logs'
  and log_attributes['request.method'] in ('GET', 'HEAD')
  and log_attributes['request.path'] like '/storage/v1/object/%'
  and toInt32OrZero(log_attributes['response.status_code']) between 200 and 299`;
  const u = new URLSearchParams({ sql: q, iso_timestamp_start: start.toISOString(), iso_timestamp_end: end.toISOString() });
  const r = await api(`/projects/${ref}/analytics/endpoints/logs?${u}`);
  if (r?.error) throw new Error(`logs ${ref}: ${JSON.stringify(r.error).slice(0, 300)}`);
  const row = (r?.result || [])[0] || {};
  return { bytes: Number(row.bytes || 0), n: Number(row.n || 0) };
}

async function lock(state, refs) {
  const locked = {};
  for (const ref of refs) {
    const rows = await sql(ref, `select id from storage.buckets where public order by id`);
    const ids = rows.map((r) => r.id);
    if (!ids.length) continue;
    if (!DRY) await sql(ref, `update storage.buckets set public = false where id = any(array(select jsonb_array_elements_text(${lit(ids)})))`);
    locked[ref] = ids;
  }
  return locked;
}

export async function main() {
  DRY = process.env.DRY_RUN === 'true';
  const IN_BASELINE = process.env.IN_BASELINE_GB || '';
  const IN_DAY = process.env.IN_CYCLE_DAY || '';
  const now = new Date();
  const rows = await sql(REF, `select value from core.settings where key = 'egress_guard'`);
  let s = rows[0]?.value || {};

  if (IN_DAY || IN_BASELINE) {
    const day = Number(IN_DAY || s.cycle_day);
    if (!(day >= 1 && day <= 31)) throw new Error('cycle_day phải là ngày 1–31 (ngày bắt đầu tháng tính phí trên trang Usage)');
    const start = cycleStart(now, day);
    s = {
      ...s,
      cycle_day: day,
      cycle_start: start.toISOString(),
      used_bytes: IN_BASELINE ? Math.round(Number(IN_BASELINE) * 1e9) : (s.used_bytes ?? 0),
      counted_until: now.toISOString(),
      baseline_at: now.toISOString(),
    };
    console.log(`Đặt điểm xuất phát: ${gb(s.used_bytes)} GB, tháng tính phí từ ${vnDate(start)}`);
  }
  if (!s.cycle_day) {
    console.log('::notice title=egress-guard::Chưa cấu hình: chạy tay với baseline_gb và cycle_day lấy từ trang Usage của Supabase.');
    summary('Khóa băng thông chưa bật: cần chạy tay với baseline_gb và cycle_day.');
    return;
  }

  const refs = await orgProjects();
  const start = cycleStart(now, s.cycle_day);

  // Sang tháng tính phí mới: mở lại, đếm lại từ 0.
  if (s.cycle_start !== start.toISOString()) {
    console.log(`Tháng tính phí mới từ ${vnDate(start)}: đặt bộ đếm về 0`);
    if (s.locked) {
      for (const [ref, ids] of Object.entries(s.locked_buckets || {})) {
        if (!DRY) await sql(ref, `update storage.buckets set public = true where id = any(array(select jsonb_array_elements_text(${lit(ids)})))`);
      }
      await closeIssue(s.issue, `Tháng tính phí mới bắt đầu ${vnDate(start)}: đã mở lại các kho Storage, app và CI tải được như cũ.`);
    }
    s = { cycle_day: s.cycle_day, cycle_start: start.toISOString(), used_bytes: 0, counted_until: start.toISOString() };
  }

  // Cộng phần log từ lần trước tới nay (log giữ ~24 giờ; trễ 2 phút cho log kịp ghi).
  const end = new Date(Math.floor((now.getTime() - 2 * 60_000) / 60_000) * 60_000);
  let from = new Date(s.counted_until || start.toISOString());
  const oldest = new Date(end.getTime() - 23.5 * HOUR);
  if (from < oldest) {
    console.log(`::warning title=egress-guard::Lỡ đo từ ${from.toISOString()} tới ${oldest.toISOString()} (log chỉ giữ 24 giờ); số đếm có thể thấp hơn thật`);
    s.gap_hours = Math.round(((s.gap_hours || 0) + (oldest - from) / HOUR) * 10) / 10;
    from = oldest;
  }
  let add = 0;
  const per = [];
  if (end > from) {
    for (const ref of refs) {
      const { bytes, n } = await storageBytes(ref, from, end);
      add += bytes;
      per.push(`${ref}: ${n} lượt, ${(bytes / 1e6).toFixed(1)} MB`);
    }
    s.used_bytes = (s.used_bytes || 0) + add;
    s.counted_until = end.toISOString();
  }
  const reopen = nextCycle(start, s.cycle_day);
  console.log(`Giờ qua: +${(add / 1e6).toFixed(1)} MB (${per.join('; ') || 'không có'}). Tháng này: ${gb(s.used_bytes)} / ${gb(LIMIT)} GB`);
  summary(`Băng thông Storage tháng này (từ ${vnDate(start)}): **${gb(s.used_bytes)} GB** / ${gb(LIMIT)} GB. Mở lại tháng sau: ${vnDate(reopen)}.`);

  if (!s.locked && !s.warned && s.used_bytes >= WARN && s.used_bytes < LIMIT) {
    const i = await issue(
      `Băng thông Supabase đã dùng ${gb(s.used_bytes)} GB (khóa ở ${gb(LIMIT)} GB)`,
      `Tháng tính phí từ ${vnDate(start)} tới ${vnDate(reopen)}. Khi chạm ${gb(LIMIT)} GB, các kho Storage công khai sẽ tự chuyển sang riêng tư tới ${vnDate(reopen)}.\n\nTheo dõi: workflow egress-guard.`,
    );
    s.warned = true;
    s.warn_issue = i?.number ?? null;
  }

  if (!s.locked && s.used_bytes >= LIMIT) {
    const locked = await lock(s, refs);
    const list = Object.entries(locked).map(([r, ids]) => `${r}: ${ids.join(', ')}`).join('; ') || 'không có kho công khai';
    console.log(`::warning title=egress-guard::Chạm hạn ${gb(LIMIT)} GB: ${DRY ? '(chạy thử) sẽ khóa' : 'đã khóa'} ${list}`);
    const i = DRY
      ? null
      : await issue(
          `Đã khóa Storage Supabase: dùng ${gb(s.used_bytes)} GB, chạm hạn ${gb(LIMIT)} GB`,
          [
            `Băng thông Storage tháng tính phí này (từ ${vnDate(start)}) đã chạm ${gb(LIMIT)} GB.`,
            '',
            `Đã chuyển sang riêng tư: ${list}. App và CI không tải nội dung từ Supabase được nữa; app vẫn chạy bằng nội dung đã có trên máy, Mẹo Nhà hiện dòng "Mẹo mới đang tạm dừng".`,
            '',
            `Tự mở lại ngày ${vnDate(reopen)} (đầu tháng tính phí sau). Mở sớm: chạy tay workflow egress-guard với unlock = true.`,
          ].join('\n'),
        );
    if (!DRY) Object.assign(s, { locked: true, locked_buckets: locked, locked_at: now.toISOString(), issue: i?.number ?? null });
  }

  if (process.env.IN_UNLOCK === 'true' && s.locked) {
    for (const [ref, ids] of Object.entries(s.locked_buckets || {})) {
      if (!DRY) await sql(ref, `update storage.buckets set public = true where id = any(array(select jsonb_array_elements_text(${lit(ids)})))`);
    }
    await closeIssue(s.issue, 'Đã mở lại các kho Storage theo lượt chạy tay (unlock).');
    // Giữ nguyên số đã dùng; lượt sau sẽ khóa lại nếu vẫn trên hạn, trừ khi đặt lại baseline.
    Object.assign(s, { locked: false, locked_buckets: {}, issue: null, unlocked_at: now.toISOString() });
    console.log('Đã mở lại theo yêu cầu.');
  }

  if (DRY) {
    console.log('Chạy thử: không ghi trạng thái.', JSON.stringify(s));
    return;
  }
  await sql(
    REF,
    `insert into core.settings (key, value) values ('egress_guard', ${lit(s)})
     on conflict (key) do update set value = excluded.value, updated_at = now()`,
  );
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main().catch((e) => {
    console.log(`::error title=egress-guard::${e.message}`);
    process.exit(1);
  });
}
