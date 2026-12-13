# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
"""chad-webui-ingest.py: which messages reach gbrain and how they are written.

Run: python3 scripts/openwebui/test_chad_webui_ingest.py   (also works under pytest)"""
import importlib.util
import unittest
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


if __name__ == "__main__":
    unittest.main()
