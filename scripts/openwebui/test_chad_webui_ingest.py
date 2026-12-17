# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
"""chad-webui-ingest.py: which messages reach gbrain and how they are written.

Run: python3 scripts/openwebui/test_chad_webui_ingest.py   (also works under pytest)"""
import importlib.util
import os
import sqlite3
import stat
import subprocess
import tempfile
import unittest
from unittest import mock
from pathlib import Path

_spec = importlib.util.spec_from_file_location("webui_ingest", Path(__file__).with_name("chad-webui-ingest.py"))
wi = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(wi)


def msg(i, parent, role="user", ts=0, children=()):
    return {"id": i, "parentId": parent, "role": role, "content": i, "timestamp": ts, "childrenIds": list(children)}


class Thread(unittest.TestCase):
    TREE = {"a": msg("a", None, ts=1, children=("b", "c")), "b": msg("b", "a", "assistant", 2), "c": msg("c", "a", "assistant", 3)}

    def ids(self, chat):
        return [m["id"] for m in wi.normalize_messages(chat)]

    def test_follows_the_active_branch_over_the_stale_list(self):
        self.assertEqual(self.ids({"history": {"messages": self.TREE, "currentId": "b"}, "messages": [self.TREE["a"]]}), ["a", "b"])

    def test_without_a_current_id_takes_the_newest_leaf(self):
        self.assertEqual(self.ids({"history": {"messages": self.TREE}}), ["a", "c"])

    def test_a_parent_cycle_terminates(self):
        loop = {"a": msg("a", "b"), "b": msg("b", "a")}
        self.assertEqual(sorted(self.ids({"history": {"messages": loop, "currentId": "a"}})), ["a", "b"])

    def test_falls_back_to_the_list_then_to_nothing(self):
        self.assertEqual(self.ids({"messages": {"x": msg("x", None, ts=2), "y": msg("y", None, ts=1)}}), ["y", "x"])
        self.assertEqual(wi.normalize_messages({}), [])


class Rendering(unittest.TestCase):
    def test_iso_accepts_seconds_milliseconds_and_passes_text_through(self):
        self.assertEqual(wi.iso(0), "1970-01-01T00:00:00Z")
        self.assertEqual(wi.iso(1_700_000_000_000), wi.iso(1_700_000_000))
        self.assertEqual(wi.iso("soon"), "soon")

    def test_operator_slug(self):
        self.assertEqual(wi.operator_slug("Jo.Anne+x@example.com"), "jo-anne-x")
        self.assertEqual(wi.operator_slug(""), "unknown")

    def test_only_text_parts_are_kept(self):
        self.assertEqual(wi.extract_text([{"type": "text", "text": "a"}, {"type": "image_url"}, {"type": "text", "text": "b"}]), "a\nb")

    def test_reply_headings_are_nested_but_code_is_untouched(self):
        body = "## Summary\n```\n# a comment\n```"
        page = wi.render_chat("c1", "u1", None, 0, 0, {"messages": [{"role": "assistant", "content": body}]}, "op@example.com")
        self.assertIn("\n#### Summary\n", page)
        self.assertIn("\n# a comment\n", page)
        self.assertIn("## 1. Assistant", page)
        self.assertIn("[op](people/op)", page)



class PruneListing(unittest.TestCase):
    """The brain listing pages through `gbrain list` and fails loudly."""

    def run_listing(self, gbrain_body):
        with tempfile.TemporaryDirectory() as d:
            gb = Path(d, "gbrain")
            gb.write_text("#!/bin/sh\n" + gbrain_body)
            gb.chmod(gb.stat().st_mode | stat.S_IEXEC)
            env = dict(os.environ, PATH=d + os.pathsep + os.environ["PATH"])
            return subprocess.run(["sh", "-c", wi.BRAIN_LISTING_CMD], capture_output=True, text=True, env=env)

    def test_pages_past_the_100_row_cap(self):
        # 250 chat pages, served 100 at a time by --offset, plus one non-chat row.
        body = (
            'o=0; while [ $# -gt 0 ]; do [ "$1" = --offset ] && o=$2; shift; done\n'
            'i=$o; while [ $i -lt 250 ] && [ $i -lt $((o+100)) ]; do printf "chat/c%d\\tt\\tx\\ty\\n" $i; i=$((i+1)); done\n'
            'printf "people/p\\tt\\tx\\ty\\n"\n'
        )
        r = self.run_listing(body)
        self.assertEqual(r.returncode, 0)
        ids = r.stdout.split()
        self.assertEqual(len(ids), 250)
        self.assertEqual(ids[0], "c0")
        self.assertNotIn("people/p", ids)

    def test_a_gbrain_failure_fails_the_listing(self):
        r = self.run_listing("exit 3\n")
        self.assertNotEqual(r.returncode, 0)


class PruneResult(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        db = Path(self.tmp.name, "webui.db")
        con = sqlite3.connect(db)
        con.execute("CREATE TABLE chat (id TEXT)")
        con.execute("INSERT INTO chat VALUES ('keep')")
        con.commit()
        con.close()
        self.patch = mock.patch.object(wi, "DB", db)
        self.patch.start()

    def tearDown(self):
        self.patch.stop()
        self.tmp.cleanup()

    def test_a_failed_listing_is_a_failure_not_done(self):
        failed = subprocess.CompletedProcess([], 255, b"", b"ssh: connect timed out")
        with mock.patch.object(wi.subprocess, "run", return_value=failed), mock.patch.object(wi, "log"):
            self.assertIs(wi.prune_deleted(apply=True), False)

    def test_a_dry_run_with_a_listing_succeeds(self):
        listed = subprocess.CompletedProcess([], 0, b"keep\ngone\n", b"")
        with mock.patch.object(wi.subprocess, "run", return_value=listed) as run, mock.patch.object(wi, "log"):
            self.assertIs(wi.prune_deleted(apply=False), True)
        self.assertEqual(run.call_count, 1)


if __name__ == "__main__":
    unittest.main()
