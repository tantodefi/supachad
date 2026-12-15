# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
"""nvidia-liveness.py: which models count as NVIDIA's, ranking, the curated
picker, and what a probe result means. Temp files only, no network.

Run: python3 scripts/openwebui/test_nvidia_liveness.py   (also works under pytest)"""
import importlib.util
import io
import json
import os
import sqlite3
import tempfile
import unittest
import unittest.mock
import urllib.error
from pathlib import Path

TMP = Path(tempfile.mkdtemp(prefix="liveness-test-"))
with unittest.mock.patch.dict(os.environ, {
    "NEMOCLAW_CREDENTIALS": str(TMP / "creds.json"), "NVIDIA_LIVENESS_FILE": str(TMP / "liveness.json"),
    "NVIDIA_LIVENESS_LOG": str(TMP / "liveness.log"), "WEBUI_DB": str(TMP / "webui.db"),
}):
    _spec = importlib.util.spec_from_file_location("nvidia_liveness", Path(__file__).with_name("nvidia-liveness.py"))
    nl = importlib.util.module_from_spec(_spec)
    _spec.loader.exec_module(nl)


def http_error(code):
    return urllib.error.HTTPError("http://x", code, "", {}, io.BytesIO(b'{"detail":"x"}'))


class Ranking(unittest.TestCase):
    def test_newer_version_beats_size_and_size_breaks_ties(self):
        ids = ["nvidia/nemotron-3-nano-4b", "nvidia/nemotron-3-ultra-550b-a55b", "nvidia/nemotron-3.5-lightning-30b-a3b"]
        self.assertEqual(sorted(ids, key=nl.rank_key, reverse=True), [
            "nvidia/nemotron-3.5-lightning-30b-a3b", "nvidia/nemotron-3-ultra-550b-a55b", "nvidia/nemotron-3-nano-4b"])

    def test_mixture_sizes_multiply(self):
        self.assertEqual(nl.rank_key("mistralai/mixtral-8x22b-instruct-v0.1")[1], 176)

    def test_featured_applies_excludes_then_the_per_provider_limit(self):
        live = ["a/m-1-7b", "a/m-2-7b", "a/embed-9-1b", "b/z-1-1b"]
        self.assertEqual(nl.compute_featured(live, {"per_provider_limit": 1, "exclude": ["*embed*"]}), ["a/m-2-7b", "b/z-1-1b"])
        self.assertEqual(nl.compute_featured(live, {"per_provider_limit": 0, "exclude": ["*embed*"]}), ["a/m-1-7b", "a/m-2-7b", "b/z-1-1b"])


class Probe(unittest.TestCase):
    def verdict(self, effect):
        with unittest.mock.patch.object(nl.urllib.request, "urlopen", side_effect=effect):
            return nl.probe("a/m", "key")[0]

    def test_only_410_is_dead_at_once(self):
        self.assertEqual(self.verdict(http_error(410)), "dead")
        self.assertEqual(self.verdict(http_error(404)), "fail")

    def test_rate_limits_server_errors_and_timeouts_never_count_against_a_model(self):
        for effect in (http_error(429), http_error(503), TimeoutError(), urllib.error.URLError("down")):
            self.assertEqual(self.verdict(effect), "transient", repr(effect))


class Database(unittest.TestCase):
    def setUp(self):
        nl.WEBUI_DB.unlink(missing_ok=True)
        con = sqlite3.connect(nl.WEBUI_DB)
        con.execute("CREATE TABLE model (id TEXT, base_model_id TEXT, is_active INTEGER, updated_at INTEGER)")
        con.execute("CREATE TABLE config (key TEXT, value TEXT)")
        con.executemany("INSERT INTO model VALUES (?,?,?,0)", [
            ("m1", "nvidia/a", 1), ("m2", "nvidia/b", 0), ("chad", "chad", 1), ("local", "nvidia/nano-local", 1)])
        con.execute("INSERT INTO config VALUES ('openai.api_base_urls', ?)",
                    (json.dumps(["https://integrate.api.nvidia.com/v1", "http://host.docker.internal:1234/v1"]),))
        con.execute("INSERT INTO config VALUES ('openai.api_configs', ?)",
                    (json.dumps({"0": {"model_ids": ["nvidia/a"]}, "1": {"model_ids": ["nvidia/nano-local"]}}),))
        con.commit()
        con.close()

    def test_probes_skip_inactive_shim_and_lm_studio_models(self):
        self.assertEqual(nl.curated_base_ids(), {"nvidia/a"})

    def test_disabling_touches_only_active_rows_of_dead_bases(self):
        self.assertEqual(nl.disable_dead_curated_models({"nvidia/a", "nvidia/b"}), 1)
        self.assertEqual(nl.disable_dead_curated_models(set()), 0)
        con = sqlite3.connect(nl.WEBUI_DB)
        active = {r[0] for r in con.execute("SELECT id FROM model WHERE is_active = 1")}
        con.close()
        self.assertEqual(active, {"chad", "local"})

    def test_featured_models_get_rows_and_wrapped_ones_stay_hidden(self):
        # nvidia/a is wrapped by the active preset m1; nvidia/new is not; m2 already exists
        con = sqlite3.connect(nl.WEBUI_DB)
        con.execute("ALTER TABLE model ADD COLUMN meta TEXT")
        con.commit()
        con.close()
        self.assertEqual(nl.register_featured_models(["nvidia/a", "nvidia/new", "m2"]), 2)
        con = sqlite3.connect(nl.WEBUI_DB)
        rows = {r[0]: (r[1], json.loads(r[2])) for r in
                con.execute("SELECT id, is_active, meta FROM model WHERE base_model_id IS NULL")}
        m2 = con.execute("SELECT base_model_id, is_active FROM model WHERE id = 'm2'").fetchone()
        con.close()
        # Both stay active (an inactive base breaks its presets); the wrapped one is hidden.
        self.assertEqual(rows, {"nvidia/a": (1, {"hidden": True}), "nvidia/new": (1, {})})
        self.assertEqual(m2, ("nvidia/b", 0))
        self.assertEqual(nl.register_featured_models(["nvidia/a", "nvidia/new"]), 0)

    def test_a_direct_or_pinned_nvidia_connection_is_reported(self):
        problems = nl.connection_problems()
        self.assertEqual(len(problems), 2)
        self.assertIn("straight to NVIDIA", problems[0])
        self.assertIn("pins 1 model ids", problems[1])
        con = sqlite3.connect(nl.WEBUI_DB)
        con.execute("UPDATE config SET value = ? WHERE key = 'openai.api_base_urls'",
                    (json.dumps(["http://host.docker.internal:3002/v1", "http://host.docker.internal:1234/v1"]),))
        con.execute("UPDATE config SET value = ? WHERE key = 'openai.api_configs'",
                    (json.dumps({"0": {"model_ids": []}, "1": {"model_ids": ["nvidia/nano-local"]}}),))
        con.commit()
        con.close()
        self.assertEqual(nl.connection_problems(), [])
        # the proxy connection counts as NVIDIA, LM Studio's ids stay excluded from probes
        self.assertEqual(nl.curated_base_ids(), {"nvidia/a"})

    def test_presets_of_unfeatured_models_hide_and_come_back(self):
        con = sqlite3.connect(nl.WEBUI_DB)
        con.execute("ALTER TABLE model ADD COLUMN meta TEXT")
        con.execute("INSERT INTO model VALUES ('admin-off', 'nvidia/a', 0, 0, '{}')")
        con.execute("INSERT INTO model VALUES ('chad-lite', 'nvidia/a', 1, 0, '{}')")
        con.commit()
        con.close()
        state = lambda: dict(sqlite3.connect(nl.WEBUI_DB).execute("SELECT id, is_active FROM model").fetchall())
        # nvidia/a probed but not featured: m1 hides; chad and LM Studio's model weren't probed
        self.assertEqual(nl.sync_presets([], {"nvidia/a", "nvidia/b"}), (1, 0))
        self.assertEqual(state(), {"m1": 0, "m2": 0, "chad": 1, "local": 1, "admin-off": 0, "chad-lite": 1})
        # featured again: only the row the sweep hid comes back, not the one an admin turned off
        self.assertEqual(nl.sync_presets(["nvidia/a"], {"nvidia/a"}), (0, 1))
        self.assertEqual(state()["m1"], 1)
        self.assertEqual(state()["admin-off"], 0)


class State(unittest.TestCase):
    def test_corrupt_state_file_starts_fresh_and_writes_round_trip(self):
        nl.LIVENESS_FILE.write_text("{broken")
        self.assertEqual(nl.load_previous(), {})
        nl.write_atomic(nl.LIVENESS_FILE, {"a": 1})
        self.assertEqual(nl.load_previous(), {"a": 1})


if __name__ == "__main__":
    unittest.main()
