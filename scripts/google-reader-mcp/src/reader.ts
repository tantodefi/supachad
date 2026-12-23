// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

// Read-only Google Sheets and Docs reader shared by the MCP tools.
//
// Files must be shared as "Anyone with the link". Sheets are queried with
// Google's own Visualization query language (gviz `tq`), so no SQL engine runs
// here. The Google API key is optional: it is needed only to list a sheet's
// tabs by name (Sheets API) and is never placed in an error message.

export const SAMPLE_ROWS = 15;
export const MAX_ROWS = 200;
export const MAX_CHARS = 50_000;
export const NOT_SHARED =
  'This file is not shared as "Anyone with the link" (or the link is wrong). ' +
  "Ask the owner to set Share > General access > Anyone with the link > Viewer.";

export class ReaderError extends Error {}

export type Fetch = (url: string, init?: RequestInit) => Promise<Response>;

export type FileRef = { kind: "sheet" | "doc"; id: string; gid: string | null };

export function parseLink(link: string): FileRef {
  let u: URL;
  try {
    u = new URL(link.trim());
  } catch {
    throw new ReaderError("not a Google Docs or Sheets link");
  }
  if (u.hostname !== "docs.google.com" && u.hostname !== "drive.google.com") {
    throw new ReaderError("not a Google Docs or Sheets link");
  }
  const m = /\/(spreadsheets|document)\/d\/([A-Za-z0-9_-]{20,})/.exec(u.pathname);
  if (!m) {
    if (/^[A-Za-z0-9_-]{20,}$/.test(u.searchParams.get("id") ?? "")) {
      throw new ReaderError("a Drive file link: open it in Sheets or Docs and paste that link");
    }
    throw new ReaderError("no file id in the link");
  }
  let gid: string | null = null;
  for (const part of [u.search.slice(1), u.hash.slice(1)]) {
    const g = /(?:^|[&#?])gid=(\d+)/.exec("&" + part);
    if (g) gid = g[1];
  }
  return { kind: m[1] === "spreadsheets" ? "sheet" : "doc", id: m[2], gid };
}

type Col = { id: string; label: string; type: string };
type Table = { cols: Col[]; rows: string[][] };

export class GoogleReader {
  private readonly fetcher: Fetch;
  private readonly key: string;

  constructor(fetcher: Fetch, key = "") {
    this.fetcher = fetcher;
    this.key = key;
  }

  // Every Google call goes through here so the key can be scrubbed from errors.
  private async get(url: string): Promise<{ status: number; type: string; body: string }> {
    let res: Response;
    try {
      res = await this.fetcher(url, { redirect: "follow" });
    } catch {
      throw new ReaderError("could not reach Google");
    }
    const body = await res.text();
    const type = res.headers.get("content-type") ?? "";
    let host = "";
    try {
      host = new URL(res.url || url).hostname;
    } catch {
      /* keep empty */
    }
    const html =
      type.includes("text/html") || /^\s*<(!doctype html|html)/i.test(body.slice(0, 200));
    if (host === "accounts.google.com" || (html && [200, 401, 403, 404].includes(res.status))) {
      throw new ReaderError(NOT_SHARED);
    }
    if (res.status === 400 || res.status === 403) {
      let detail = "";
      try {
        detail = String(JSON.parse(body)?.error?.message ?? "");
      } catch {
        /* not JSON */
      }
      if (/api key|API_KEY/i.test(detail)) {
        throw new ReaderError("Google rejected the API key: " + this.scrub(detail).slice(0, 200));
      }
      throw new ReaderError(NOT_SHARED);
    }
    if (res.status === 404) throw new ReaderError(NOT_SHARED);
    if (res.status !== 200) throw new ReaderError(`Google answered HTTP ${res.status}`);
    return { status: res.status, type, body };
  }

  scrub(text: string): string {
    return this.key ? text.split(this.key).join("[key]") : text;
  }

  // ── Sheets ────────────────────────────────────────────────────────────────
  private sheet(link: string): FileRef {
    const f = parseLink(link);
    if (f.kind !== "sheet") throw new ReaderError("that link is a Google Doc; use the doc tools");
    return f;
  }

  async tabs(link: string): Promise<{ title: string; gid: string; rows?: number }[]> {
    const f = this.sheet(link);
    if (!this.key) return [{ title: `gid ${f.gid ?? "0"}`, gid: f.gid ?? "0" }];
    const q = new URLSearchParams({
      fields: "sheets.properties(sheetId,title,gridProperties(rowCount))",
      key: this.key,
    });
    const { body } = await this.get(`https://sheets.googleapis.com/v4/spreadsheets/${f.id}?${q}`);
    const meta = JSON.parse(body) as {
      sheets?: {
        properties: { sheetId: number; title: string; gridProperties?: { rowCount?: number } };
      }[];
    };
    return (meta.sheets ?? []).map((s) => ({
      title: s.properties.title,
      gid: String(s.properties.sheetId),
      rows: s.properties.gridProperties?.rowCount,
    }));
  }

  // Runs one gviz query against a tab: a gid (digits) or a tab title.
  async gviz(link: string, tq: string, tab = ""): Promise<Table> {
    const f = this.sheet(link);
    const q = new URLSearchParams({ tqx: "out:json", headers: "1", tq });
    const pick = tab.trim();
    if (pick && /^\d+$/.test(pick)) q.set("gid", pick);
    else if (pick) q.set("sheet", pick);
    else if (f.gid) q.set("gid", f.gid);
    const { body } = await this.get(`https://docs.google.com/spreadsheets/d/${f.id}/gviz/tq?${q}`);
    const start = body.indexOf("(");
    const end = body.lastIndexOf(")");
    let resp: {
      status?: string;
      errors?: { reason?: string; message?: string; detailed_message?: string }[];
      table?: {
        cols: { id: string; label?: string; type?: string }[];
        rows?: { c: ({ v?: unknown; f?: string } | null)[] }[];
      };
    };
    try {
      resp = JSON.parse(body.slice(start + 1, end));
    } catch {
      throw new ReaderError("Google sent a response this reader cannot parse");
    }
    if (resp.status === "error") {
      const e = resp.errors?.[0] ?? {};
      if (e.reason === "access_denied" || e.reason === "user_not_authenticated")
        throw new ReaderError(NOT_SHARED);
      const msg = (e.detailed_message || e.message || e.reason || "unknown error").split("\n")[0];
      throw new ReaderError(this.scrub(`query error: ${msg}`));
    }
    const cols = (resp.table?.cols ?? []).map((c) => ({
      id: c.id,
      label: (c.label ?? "").trim(),
      type: c.type ?? "string",
    }));
    const rows = (resp.table?.rows ?? []).map((r) => cols.map((_, i) => show(r.c?.[i])));
    return { cols, rows };
  }

  async schema(link: string, tab = ""): Promise<string> {
    const out: string[] = [];
    if (this.key) {
      const tabs = await this.tabs(link);
      out.push("Tabs: " + tabs.map((t) => `${t.title} (gid ${t.gid})`).join("; "));
    }
    const all = await this.gviz(link, "select *", tab);
    const rowCount = all.rows.length;
    // Hide columns with no header and no values (sheets often carry empty trailing columns).
    const keep = all.cols.map((c, i) => Boolean(c.label) || all.rows.some((r) => r[i] !== ""));
    const cols = all.cols.filter((_, i) => keep[i]);
    const rows = all.rows.map((r) => r.filter((_, i) => keep[i]));
    const hidden = all.cols.length - cols.length;
    out.push(
      `Tab ${tab || "(link's tab)"}: ${rowCount} rows, ${cols.length} columns` +
        (hidden ? ` (${hidden} empty columns hidden)` : ""),
    );
    out.push("Columns (use the letter in queries):");
    for (const c of cols)
      out.push(`  ${c.id}  ${c.label ? JSON.stringify(c.label) : "(no header)"}  ${c.type}`);
    out.push(`First ${Math.min(SAMPLE_ROWS, rowCount)} rows:`);
    out.push(format(cols, rows.slice(0, SAMPLE_ROWS)));
    return cap(out.join("\n"));
  }

  async query(link: string, tq: string, tab = ""): Promise<string> {
    if (!tq.trim()) throw new ReaderError("empty query; for example: select A, sum(C) group by A");
    const t = await this.gviz(link, tq, tab);
    const more = t.rows.length > MAX_ROWS;
    const txt = format(t.cols, t.rows.slice(0, MAX_ROWS));
    return cap(
      txt +
        (more
          ? `\n(first ${MAX_ROWS} of ${t.rows.length} rows shown; add where/limit to narrow)`
          : ""),
    );
  }

  // ── Docs ──────────────────────────────────────────────────────────────────
  async docMarkdown(link: string): Promise<string> {
    const f = parseLink(link);
    if (f.kind !== "doc") throw new ReaderError("that link is a Google Sheet; use the sheet tools");
    const url = this.key
      ? `https://www.googleapis.com/drive/v3/files/${f.id}/export?` +
        new URLSearchParams({ mimeType: "text/markdown", key: this.key })
      : `https://docs.google.com/document/d/${f.id}/export?format=md`;
    return (await this.get(url)).body;
  }

  async outline(link: string): Promise<string> {
    const secs = sections(await this.docMarkdown(link));
    const lines = secs
      .map(([lvl, title, text], i) =>
        i || text
          ? `${i}. ${"  ".repeat(lvl - 1)}${title}  (${text.length.toLocaleString("en-US")} chars)`
          : "",
      )
      .filter(Boolean);
    return cap("Sections (read one with its number or heading):\n" + lines.join("\n"));
  }

  async section(link: string, which: string): Promise<string> {
    const secs = sections(await this.docMarkdown(link));
    const w = which.trim();
    if (/^\d+$/.test(w) && Number(w) < secs.length) return cap(secs[Number(w)][2]);
    const lw = w.toLowerCase();
    const hit =
      secs.find((s) => s[1].toLowerCase() === lw) ??
      secs.find((s) => s[1].toLowerCase().includes(lw));
    if (!hit || !lw)
      throw new ReaderError(
        `no section ${JSON.stringify(which)}; run the outline tool for the list`,
      );
    return cap(hit[2]);
  }
}

function show(cell: { v?: unknown; f?: string } | null | undefined): string {
  if (!cell) return "";
  if (typeof cell.f === "string") return cell.f;
  if (cell.v === null || cell.v === undefined) return "";
  return String(cell.v);
}

export function format(cols: Col[], rows: string[][]): string {
  const head = cols.map((c) => c.label || c.id);
  const esc = (s: string) => s.replace(/\|/g, "\\|").replace(/\r?\n/g, " ");
  return [head, head.map(() => "---"), ...rows]
    .map((r) => "| " + r.map(esc).join(" | ") + " |")
    .join("\n");
}

export function cap(s: string): string {
  return s.length <= MAX_CHARS
    ? s
    : s.slice(0, MAX_CHARS) + `\n… (cut at ${MAX_CHARS.toLocaleString("en-US")} characters)`;
}

// Markdown → [level, heading, text]. Section 0 is the text before the first heading.
export function sections(md: string): [number, string, string][] {
  const secs: [number, string, string][] = [];
  let cur: [number, string, string[]] = [0, "(top)", []];
  for (const line of md.split(/\r?\n/)) {
    const m = /^(#{1,6})\s+(.*?)\s*#*\s*$/.exec(line);
    if (m) {
      secs.push([cur[0] || 1, cur[1], cur[2].join("\n").trim()]);
      cur = [m[1].length, m[2].replace(/[*_`]/g, ""), [line]];
    } else {
      cur[2].push(line);
    }
  }
  secs.push([cur[0] || 1, cur[1], cur[2].join("\n").trim()]);
  return secs;
}
