"""
title: Google Reader
description: Read-only access to Google Sheets and Docs shared as "Anyone with the link": sheet schema, SQL over a tab, doc outline and sections.
version: 0.1.0
license: Apache-2.0
requirements:
"""

# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# One file, three uses:
#   - Chad's skill runs it as a CLI in the sandbox:
#       python3 google_reader.py schema|query|tabs|outline|section <link> [...]
#   - Open WebUI loads it as a tool (class Tools at the bottom) for the base models.
#   - Tests import it (scripts/openwebui/tools/test_google_reader.py).
# Standard library only (the sandbox has no pandas/duckdb): urllib for HTTP,
# sqlite3 in memory for queries. Read-only: it only ever sends GET requests.
#
# Key: GOOGLE_API_KEY (env, or the sandbox's credentials.json). With a key it
# uses the Sheets API (all tabs, by name) and Drive export; without one it falls
# back to the public CSV/Markdown export of the tab or doc in the link. Either
# way only files shared as "Anyone with the link" can be read.

import csv
import io
import json
import os
import re
import sqlite3
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

UA = "chad-google-reader/0.1"
TIMEOUT = 30
CACHE_TTL = 300  # seconds
SAMPLE_ROWS = 15
MAX_ROWS = 200
MAX_CHARS = 50_000
NOT_SHARED = ('This file is not shared as "Anyone with the link" (or the link is wrong). '
              'Ask the owner to set Share > General access > Anyone with the link > Viewer.')


class ReaderError(Exception):
    pass


def parse_link(link: str) -> dict:
    """Any docs.google.com Sheets/Docs link → {"kind": "sheet"|"doc", "id", "gid"}."""
    u = urllib.parse.urlparse(link.strip())
    if u.hostname not in ("docs.google.com", "drive.google.com"):
        raise ReaderError("not a Google Docs or Sheets link")
    m = re.search(r"/(spreadsheets|document)/d/([A-Za-z0-9_-]{20,})", u.path)
    if not m:
        m2 = re.search(r"[?&]id=([A-Za-z0-9_-]{20,})", "?" + u.query)
        if not m2:
            raise ReaderError("no file id in the link")
        raise ReaderError("a Drive file link: open it in Sheets or Docs and paste that link")
    kind = "sheet" if m.group(1) == "spreadsheets" else "doc"
    gid = None
    for part in (u.fragment, u.query):
        g = re.search(r"(?:^|[&#?])gid=(\d+)", "&" + part)
        if g:
            gid = g.group(1)
    return {"kind": kind, "id": m.group(2), "gid": gid}


def api_key() -> str:
    k = os.environ.get("GOOGLE_API_KEY", "").strip()
    if k:
        return k
    try:
        with open("/sandbox/.nemoclaw/credentials.json") as fh:
            return str(json.load(fh).get("GOOGLE_API_KEY", "")).strip()
    except (OSError, ValueError):
        return ""


def _http_get(url: str):
    """GET → (status, content_type, final_host, body bytes). Never raises on HTTP errors."""
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
            return r.status, r.headers.get("Content-Type", ""), urllib.parse.urlparse(r.geturl()).hostname, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.headers.get("Content-Type", "") if e.headers else "", None, e.read() or b""
    except urllib.error.URLError as e:
        raise ReaderError(f"could not reach Google ({e.reason})") from None


class GoogleReader:
    def __init__(self, key: str | None = None, fetch=None, ttl: int = CACHE_TTL, clock=time.monotonic):
        self.key = api_key() if key is None else key
        self.fetch = fetch or _http_get
        self.ttl, self.clock, self.cache = ttl, clock, {}

    # ── HTTP ────────────────────────────────────────────────────────────────
    def _get(self, url: str) -> bytes:
        """Raises ReaderError; the key never appears in the message."""
        hit = self.cache.get(url)
        if hit and self.clock() - hit[0] < self.ttl:
            return hit[1]
        status, ctype, host, body = self.fetch(url)
        looks_html = "text/html" in ctype or body[:200].lstrip().lower().startswith((b"<!doctype html", b"<html"))
        if host == "accounts.google.com" or (looks_html and status in (200, 401, 403, 404)):
            raise ReaderError(NOT_SHARED)
        if status in (401, 403, 404):
            detail = ""
            try:
                detail = json.loads(body).get("error", {}).get("message", "")
            except (ValueError, AttributeError):
                pass
            if "API key" in detail or "API_KEY" in detail:
                raise ReaderError("Google rejected the API key: " + detail[:200])
            raise ReaderError(NOT_SHARED)
        if status != 200:
            raise ReaderError(f"Google answered HTTP {status}")
        self.cache[url] = (self.clock(), body)
        return body

    def _api(self, url: str, **params) -> dict:
        params["key"] = self.key
        return json.loads(self._get(url + "?" + urllib.parse.urlencode(params)))

    # ── Sheets ──────────────────────────────────────────────────────────────
    def tabs(self, link: str) -> list[dict]:
        f = self._sheet(link)
        if not self.key:
            return [{"title": f"gid {f['gid'] or 0}", "gid": f["gid"] or "0"}]
        meta = self._api(f"https://sheets.googleapis.com/v4/spreadsheets/{f['id']}",
                         fields="sheets.properties(sheetId,title,gridProperties(rowCount,columnCount))")
        return [{"title": s["properties"]["title"], "gid": str(s["properties"]["sheetId"]),
                 "grid_rows": s["properties"].get("gridProperties", {}).get("rowCount")}
                for s in meta.get("sheets", [])]

    def read_tab(self, link: str, tab: str = "") -> tuple[str, list[list[str]]]:
        """→ (tab title, rows incl. header). tab = title or gid; default = the link's tab, else the first."""
        f = self._sheet(link)
        if not self.key:
            if tab and not tab.isdigit():
                raise ReaderError("without GOOGLE_API_KEY only the tab in the link (or a gid) can be read")
            gid = tab or f["gid"] or "0"
            body = self._get(f"https://docs.google.com/spreadsheets/d/{f['id']}/export?format=csv&gid={gid}")
            return f"gid {gid}", [r for r in csv.reader(io.StringIO(body.decode("utf-8-sig")))]
        tabs = self.tabs(link)
        pick = next((t for t in tabs if tab and (t["title"] == tab or t["gid"] == tab)), None)
        if tab and not pick:
            raise ReaderError(f"no tab {tab!r}; tabs: " + ", ".join(t["title"] for t in tabs))
        pick = pick or next((t for t in tabs if t["gid"] == f["gid"]), None) or tabs[0]
        rng = "'" + pick["title"].replace("'", "''") + "'"
        data = self._api(f"https://sheets.googleapis.com/v4/spreadsheets/{f['id']}/values/{urllib.parse.quote(rng, safe='')}",
                         valueRenderOption="FORMATTED_VALUE", majorDimension="ROWS")
        return pick["title"], [[str(c) for c in r] for r in data.get("values", [])]

    def _sheet(self, link):
        f = parse_link(link)
        if f["kind"] != "sheet":
            raise ReaderError("that link is a Google Doc; use the doc commands")
        return f

    def _table(self, link, tab=""):
        title, rows = self.read_tab(link, tab)
        rows = [r for r in rows if any(c.strip() for c in r)]
        if not rows:
            return title, [], [], []
        width = max(len(r) for r in rows)
        header, seen = [], {}
        for i, h in enumerate(rows[0] + [""] * (width - len(rows[0]))):
            name = re.sub(r"\s+", " ", h.strip()) or f"col{i + 1}"
            n = seen[name] = seen.get(name, 0) + 1
            header.append(name if n == 1 else f"{name}_{n}")
        body = [r + [""] * (width - len(r)) for r in rows[1:]]
        types = [_col_type([r[i] for r in body]) for i in range(width)]
        return title, header, types, body

    def schema(self, link: str, tab: str = "") -> str:
        title, header, types, body = self._table(link, tab)
        out = []
        if self.key:
            out.append("Tabs: " + "; ".join(f"{t['title']} (gid {t['gid']})" for t in self.tabs(link)))
        out.append(f"Tab {title}: {len(body)} rows, {len(header)} columns (SQL table name: t)")
        out += [f'  "{h}" {ty}' for h, ty in zip(header, types)]
        out.append(f"First {min(SAMPLE_ROWS, len(body))} rows:")
        out.append(_fmt(header, body[:SAMPLE_ROWS]))
        return _cap("\n".join(out))

    def query(self, link: str, sql: str, tab: str = "") -> str:
        title, header, types, body = self._table(link, tab)
        if not header:
            return f"Tab {title} is empty."
        db = sqlite3.connect(":memory:")
        cols = ", ".join(f'"{h.replace(chr(34), "")}" {"REAL" if ty in ("integer", "number") else "TEXT"}'
                         for h, ty in zip(header, types))
        db.execute(f"CREATE TABLE t ({cols})")
        conv = [_num if ty in ("integer", "number") else (lambda v: v) for ty in types]
        db.executemany(f"INSERT INTO t VALUES ({', '.join('?' * len(header))})",
                       [[c(v) for c, v in zip(conv, r)] for r in body])
        db.execute("PRAGMA query_only = ON")
        try:
            cur = db.execute(sql)
        except sqlite3.Error as e:
            raise ReaderError(f"SQL error: {e} (the table is t; columns: {', '.join(header)})") from None
        names = [d[0] for d in cur.description or []]
        rows = cur.fetchmany(MAX_ROWS + 1)
        more = len(rows) > MAX_ROWS
        txt = _fmt(names, [[_show(v) for v in r] for r in rows[:MAX_ROWS]])
        return _cap(txt + (f"\n(first {MAX_ROWS} rows shown; add LIMIT/WHERE to narrow)" if more else ""))

    # ── Docs ────────────────────────────────────────────────────────────────
    def doc_markdown(self, link: str) -> str:
        f = parse_link(link)
        if f["kind"] != "doc":
            raise ReaderError("that link is a Google Sheet; use the sheet commands")
        if self.key:
            url = (f"https://www.googleapis.com/drive/v3/files/{f['id']}/export?"
                   + urllib.parse.urlencode({"mimeType": "text/markdown", "key": self.key}))
        else:
            url = f"https://docs.google.com/document/d/{f['id']}/export?format=md"
        return self._get(url).decode("utf-8", "replace")

    def outline(self, link: str) -> str:
        secs = _sections(self.doc_markdown(link))
        lines = [f"{i}. {'  ' * (lvl - 1)}{title}  ({len(text):,} chars)"
                 for i, (lvl, title, text) in enumerate(secs) if i or text]
        return _cap("Sections (read one with its number or heading):\n" + "\n".join(lines))

    def section(self, link: str, which: str) -> str:
        secs = _sections(self.doc_markdown(link))
        w = which.strip()
        if w.isdigit() and int(w) < len(secs):
            return _cap(secs[int(w)][2])
        hit = [s for s in secs if s[1].lower() == w.lower()] or [s for s in secs if w.lower() in s[1].lower()]
        if not hit:
            raise ReaderError(f"no section {which!r}; run outline for the list")
        return _cap(hit[0][2])


def _col_type(vals):
    vals = [v.strip() for v in vals if v.strip()]
    if not vals:
        return "empty"
    if all(re.fullmatch(r"[-+]?\d+", v.replace(",", "")) for v in vals):
        return "integer"
    if all(_num(v) is not None for v in vals):
        return "number"
    if all(re.fullmatch(r"\d{4}-\d{2}-\d{2}.*|\d{1,2}/\d{1,2}/\d{2,4}.*", v) for v in vals):
        return "date"
    return "text"


def _num(v):
    s = v.strip().replace(",", "").replace("$", "").rstrip("%")
    try:
        return float(s) if s else None
    except ValueError:
        return None


def _show(v):
    if isinstance(v, float) and v.is_integer():
        return str(int(v))
    return "" if v is None else str(v)


def _fmt(header, rows):
    out = [" | ".join(header)] + [" | ".join(r) for r in rows]
    return "\n".join(out)


def _cap(s):
    return s if len(s) <= MAX_CHARS else s[:MAX_CHARS] + f"\n… (cut at {MAX_CHARS:,} characters)"


def _sections(md):
    """Markdown → [(level, heading, text)]. Section 0 is the text before the first
    heading (may be empty), so headings are always numbered from 1."""
    secs, cur = [], [0, "(top)", []]
    for line in md.splitlines():
        m = re.match(r"(#{1,6})\s+(.*?)\s*#*\s*$", line)
        if m:
            secs.append((cur[0] or 1, cur[1], "\n".join(cur[2]).strip()))
            cur = [len(m.group(1)), re.sub(r"[*_`]", "", m.group(2)), [line]]
        else:
            cur[2].append(line)
    secs.append((cur[0] or 1, cur[1], "\n".join(cur[2]).strip()))
    return secs


# ── CLI (Chad's skill) ─────────────────────────────────────────────────────
USAGE = """usage: google_reader.py COMMAND LINK [ARG]
  tabs    LINK              list a sheet's tabs (needs GOOGLE_API_KEY; else the link's tab)
  schema  LINK [TAB]        columns, types, row count and 15 sample rows
  query   LINK SQL [TAB]    SQL over the tab as table t (at most 200 rows back)
  outline LINK              a doc's headings, numbered
  section LINK N|HEADING    one section of a doc"""


def main(argv):
    if len(argv) < 2 or argv[0] not in ("tabs", "schema", "query", "outline", "section"):
        print(USAGE, file=sys.stderr)
        return 2
    r = GoogleReader()
    cmd, link, rest = argv[0], argv[1], argv[2:]
    try:
        if cmd == "tabs":
            print("\n".join(f"{t['title']} (gid {t['gid']})" for t in r.tabs(link)))
        elif cmd == "schema":
            print(r.schema(link, rest[0] if rest else ""))
        elif cmd == "query":
            if not rest:
                print(USAGE, file=sys.stderr)
                return 2
            print(r.query(link, rest[0], rest[1] if len(rest) > 1 else ""))
        elif cmd == "outline":
            print(r.outline(link))
        else:
            if not rest:
                print(USAGE, file=sys.stderr)
                return 2
            print(r.section(link, rest[0]))
    except ReaderError as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    return 0


# ── Open WebUI tool (base models) ──────────────────────────────────────────
try:
    from pydantic import BaseModel, Field
except ImportError:  # the sandbox CLI does not need pydantic
    BaseModel = object

    def Field(default=None, **_):  # noqa: N802
        return default


class Tools:
    class Valves(BaseModel):
        GOOGLE_API_KEY: str = Field(default="", description="Google API key limited to the Sheets and Drive APIs (optional)")

    def __init__(self):
        self.valves = self.Valves()
        self._reader = None

    def _r(self):
        key = getattr(self.valves, "GOOGLE_API_KEY", "") or api_key()
        if self._reader is None or self._reader.key != key:
            self._reader = GoogleReader(key=key)
        return self._reader

    def _run(self, fn, *a):
        try:
            return fn(*a)
        except ReaderError as e:
            return f"Error: {e}"

    def google_sheet_schema(self, link: str, tab: str = "") -> str:
        """
        Describe a Google Sheet before answering questions about it: its tabs, the columns and types of one tab, the row count and 15 sample rows. Call this first for any docs.google.com/spreadsheets link.
        :param link: The Google Sheets link the user pasted.
        :param tab: Optional tab name or gid; defaults to the tab in the link.
        """
        return self._run(self._r().schema, link, tab)

    def google_sheet_query(self, link: str, sql: str, tab: str = "") -> str:
        """
        Run a read-only SQLite query over one tab of a Google Sheet, loaded as table t. Use the column names from google_sheet_schema, quoted with double quotes. Returns at most 200 rows; aggregate or filter rather than selecting everything.
        :param link: The Google Sheets link.
        :param sql: A SELECT statement over table t.
        :param tab: Optional tab name or gid.
        """
        return self._run(self._r().query, link, sql, tab)

    def google_doc_outline(self, link: str) -> str:
        """
        List the numbered headings of a Google Doc with each section's size. Call this first for any docs.google.com/document link, then read only the sections you need.
        :param link: The Google Docs link the user pasted.
        """
        return self._run(self._r().outline, link)

    def google_doc_section(self, link: str, section: str) -> str:
        """
        Read one section of a Google Doc, by its number from google_doc_outline or by heading text.
        :param link: The Google Docs link.
        :param section: The section number or heading.
        """
        return self._run(self._r().section, link, section)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
