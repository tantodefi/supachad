# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
"""google_reader.py with HTTP mocked. Run: python3 scripts/openwebui/tools/test_google_reader.py
GOOGLE_READER_LIVE=1 also reads a public Google sample sheet and doc (network, no key)."""

import importlib.util
import json
import os
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("gr", Path(__file__).with_name("google_reader.py"))
gr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gr)

SID = "1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms"
DID = "1AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcd"
SHEET = f"https://docs.google.com/spreadsheets/d/{SID}/edit#gid=42"
DOC = f"https://docs.google.com/document/d/{DID}/edit?usp=sharing"
CSV = b"Name,Reps,Weight,Date\nSquat,5,\"1,200\",2026-01-02\nBench,5,135,2026-01-03\nRow,,95.5,2026-01-04\n"
MD = b"Intro line\n\n# Plan\nWeek one.\n\n## Day 1\nSquat 5x5\n\n# Notes\nEat.\n"
LOGIN = b"<!DOCTYPE html><html><title>Sign in</title></html>"


class Fake:
    def __init__(self, routes):
        self.routes, self.calls = routes, []

    def __call__(self, url):
        self.calls.append(url)
        for frag, resp in self.routes.items():
            if frag in url:
                return resp
        return 404, "application/json", None, b'{"error":{"message":"not found"}}'


def reader(routes, key=""):
    f = Fake(routes)
    return gr.GoogleReader(key=key, fetch=f), f


class Links(unittest.TestCase):
    def test_sheet_with_gid(self):
        self.assertEqual(gr.parse_link(SHEET), {"kind": "sheet", "id": SID, "gid": "42"})

    def test_doc_and_query_gid(self):
        self.assertEqual(gr.parse_link(DOC)["kind"], "doc")
        self.assertEqual(gr.parse_link(f"https://docs.google.com/spreadsheets/d/{SID}/export?format=csv&gid=7")["gid"], "7")

    def test_not_google(self):
        with self.assertRaises(gr.ReaderError):
            gr.parse_link("https://example.com/spreadsheets/d/" + SID)


class SheetsNoKey(unittest.TestCase):
    def test_csv_export_of_the_link_tab(self):
        r, f = reader({"export?format=csv&gid=42": (200, "text/csv", "doc-0s-docs.googleusercontent.com", CSV)})
        out = r.schema(SHEET)
        self.assertIn("3 rows, 4 columns", out)
        self.assertIn('"Reps" integer', out)
        self.assertIn('"Weight" number', out)
        self.assertIn('"Date" date', out)
        self.assertNotIn("key=", f.calls[0])

    def test_query_sums_numbers_and_is_read_only(self):
        r, _ = reader({"export?format=csv": (200, "text/csv", None, CSV)})
        self.assertIn("1430.5", r.query(SHEET, 'SELECT SUM("Weight") AS w FROM t'))
        with self.assertRaises(gr.ReaderError):
            r.query(SHEET, "DELETE FROM t")

    def test_query_caps_rows(self):
        big = b"n\n" + b"\n".join(str(i).encode() for i in range(500))
        r, _ = reader({"export?format=csv": (200, "text/csv", None, big)})
        out = r.query(SHEET, "SELECT n FROM t")
        self.assertEqual(len(out.splitlines()), 1 + gr.MAX_ROWS + 1)
        self.assertIn("first 200 rows", out)

    def test_named_tab_needs_a_key(self):
        r, _ = reader({})
        with self.assertRaises(gr.ReaderError):
            r.read_tab(SHEET, "Sheet2")

    def test_sign_in_page_means_not_shared(self):
        r, _ = reader({"export": (200, "text/html; charset=utf-8", "accounts.google.com", LOGIN)})
        with self.assertRaises(gr.ReaderError) as e:
            r.schema(SHEET)
        self.assertIn("Anyone with the link", str(e.exception))

    def test_cache_reuses_a_fetch(self):
        r, f = reader({"export": (200, "text/csv", None, CSV)})
        r.schema(SHEET)
        r.query(SHEET, "SELECT COUNT(*) FROM t")
        self.assertEqual(len(f.calls), 1)


class SheetsWithKey(unittest.TestCase):
    META = json.dumps({"sheets": [{"properties": {"sheetId": 0, "title": "Log", "gridProperties": {"rowCount": 1000}}},
                                  {"properties": {"sheetId": 42, "title": "Max's PRs"}}]}).encode()
    VALUES = json.dumps({"values": [["Lift", "Kg"], ["Squat", "180"], ["Pull"]]}).encode()

    def routes(self):
        return {"/values/": (200, "application/json", None, self.VALUES),
                f"/spreadsheets/{SID}?": (200, "application/json", None, self.META)}

    def test_lists_tabs_and_reads_the_link_tab_by_name(self):
        r, f = reader(self.routes(), key="K123")
        self.assertEqual([t["title"] for t in r.tabs(SHEET)], ["Log", "Max's PRs"])
        title, rows = r.read_tab(SHEET)
        self.assertEqual(title, "Max's PRs")
        self.assertIn("%27Max%27%27s%20PRs%27", f.calls[-1])
        self.assertEqual(rows[2], ["Pull"])

    def test_schema_pads_short_rows(self):
        r, _ = reader(self.routes(), key="K")
        out = r.schema(SHEET, "Log")
        self.assertIn("Tabs: Log (gid 0); Max's PRs (gid 42)", out)
        self.assertIn("2 rows, 2 columns", out)

    def test_unknown_tab(self):
        r, _ = reader(self.routes(), key="K")
        with self.assertRaises(gr.ReaderError):
            r.read_tab(SHEET, "Nope")

    def test_bad_key_message_never_contains_the_key(self):
        bad = (400, "application/json", None, b'{"error":{"message":"API key not valid."}}')
        r, _ = reader({"sheets.googleapis.com": bad}, key="SECRET-KEY")
        with self.assertRaises(gr.ReaderError) as e:
            r.tabs(SHEET)
        self.assertNotIn("SECRET-KEY", str(e.exception))

    def test_private_file_via_api(self):
        r, _ = reader({"sheets.googleapis.com": (403, "application/json", None, b'{"error":{"message":"The caller does not have permission"}}')}, key="K")
        with self.assertRaises(gr.ReaderError) as e:
            r.tabs(SHEET)
        self.assertIn("Anyone with the link", str(e.exception))


class Docs(unittest.TestCase):
    def test_outline_then_section(self):
        r, f = reader({"export?format=md": (200, "text/markdown", None, MD)})
        out = r.outline(DOC)
        self.assertIn("1. Plan", out)
        self.assertIn("2.   Day 1", out)
        self.assertIn("Squat 5x5", r.section(DOC, "2"))
        self.assertIn("Eat.", r.section(DOC, "notes"))
        self.assertEqual(len(f.calls), 1)

    def test_key_uses_drive_export(self):
        r, f = reader({"drive/v3/files": (200, "text/markdown", None, MD)}, key="K")
        r.outline(DOC)
        self.assertIn("mimeType=text%2Fmarkdown", f.calls[0])

    def test_long_section_is_capped(self):
        r, _ = reader({"export": (200, "text/markdown", None, b"# Big\n" + b"x" * 80_000)})
        self.assertLessEqual(len(r.section(DOC, "1")), gr.MAX_CHARS + 60)

    def test_sheet_link_to_doc_command(self):
        r, _ = reader({})
        with self.assertRaises(gr.ReaderError):
            r.outline(SHEET)


class Surfaces(unittest.TestCase):
    def test_openwebui_tool_returns_errors_as_text(self):
        t = gr.Tools()
        t._reader = gr.GoogleReader(key="", fetch=Fake({"export": (200, "text/html", "accounts.google.com", LOGIN)}))
        self.assertTrue(t.google_sheet_schema(SHEET).startswith("Error: This file is not shared"))

    def test_cli_usage(self):
        self.assertEqual(gr.main([]), 2)


@unittest.skipUnless(os.environ.get("GOOGLE_READER_LIVE"), "set GOOGLE_READER_LIVE=1 for live reads")
class Live(unittest.TestCase):
    # Google's own public sample spreadsheet from the Sheets API quickstart.
    def test_public_sample_sheet(self):
        out = gr.GoogleReader(key="").schema(f"https://docs.google.com/spreadsheets/d/{SID}/edit#gid=0")
        self.assertIn("Student Name", out)

    # Google's public Docs API quickstart sample (one short paragraph, no headings).
    def test_public_sample_doc(self):
        out = gr.GoogleReader(key="").outline("https://docs.google.com/document/d/195j9eDD3ccgjQRttHhJPymLJUCOUjs-jmwTrekvdjFE/edit")
        self.assertTrue(out.startswith("Sections"))
        self.assertIn("0. (top)", out)


if __name__ == "__main__":
    unittest.main()
