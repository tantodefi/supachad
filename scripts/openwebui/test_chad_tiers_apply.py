# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
"""chad-tiers-apply.py: the shared `chad` agent stays operators-only and every
other model stays public. Runs the script itself against a temp webui.db.

Run: python3 scripts/openwebui/test_chad_tiers_apply.py   (also works under pytest)"""
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("chad-tiers-apply.py")


class Tiers(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.db, self.creds = Path(tmp.name) / "webui.db", Path(tmp.name) / "creds.json"
        self.creds.write_text(json.dumps({"CHAD_OPERATOR_ALLOWLIST": "Op@Example.com"}))
        con = sqlite3.connect(self.db)
        con.executescript("""
            CREATE TABLE user (id TEXT, email TEXT, settings TEXT);
            CREATE TABLE model (id TEXT, base_model_id TEXT, is_active INTEGER, meta TEXT, params TEXT, updated_at INTEGER);
            CREATE TABLE access_grant (id TEXT, resource_type TEXT, resource_id TEXT, principal_type TEXT,
                                       principal_id TEXT, permission TEXT, created_at INTEGER);
            CREATE TABLE config (key TEXT, value TEXT, updated_at INTEGER);
            INSERT INTO user VALUES ('u-op', 'op@example.com', NULL), ('u-free', 'free@example.com', NULL);
            INSERT INTO model VALUES ('chad', 'chad', 1, '{}', '{}', 0), ('chad-lite', 'old', 0, '{}', '{}', 0),
                                     ('open-model', 'x/y', 1, '{}', '{}', 0);
            INSERT INTO access_grant VALUES ('g0', 'model', 'chad', 'user', '*', 'read', 0);
        """)
        con.execute("INSERT INTO config VALUES ('terminal_server.connections', ?, 0)",
                    (json.dumps([{"id": "t1", "config": {"access_grants": [{"principal_type": "user", "principal_id": "*"}]}}]),))
        con.commit()
        con.close()

    def run_script(self, *args):
        env = {**os.environ, "WEBUI_DB": str(self.db), "CHAD_HOST_CREDS": str(self.creds)}
        return subprocess.run([sys.executable, str(SCRIPT), *args], env=env, capture_output=True, text=True)

    def q(self, sql):
        con = sqlite3.connect(self.db)
        try:
            return con.execute(sql).fetchall()
        finally:
            con.close()

    def grants(self):
        return set(self.q("SELECT resource_id, principal_id FROM access_grant"))

    def test_apply_makes_chad_operator_only_and_everything_else_public(self):
        r = self.run_script()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.grants(), {("chad", "u-op"), ("chad-lite", "*"), ("open-model", "*"),
                                         ("x/y", "*"), ("nvidia/nemotron-3.5-lightning-30b-a3b", "*")})
        self.assertFalse(json.loads(self.q("SELECT meta FROM model WHERE id='chad'")[0][0])["capabilities"]["memory"])
        self.assertEqual(self.q("SELECT is_active FROM model WHERE id='chad-lite'"), [(1,)])
        conns = json.loads(self.q("SELECT value FROM config WHERE key='terminal_server.connections'")[0][0])
        self.assertEqual([g["principal_id"] for g in conns[0]["config"]["access_grants"]], ["u-op"])

    def test_second_run_changes_nothing(self):
        self.run_script()
        self.assertIn("changes=0", self.run_script().stdout)
        self.assertEqual(self.run_script("--check").returncode, 0)

    def test_check_reports_drift_without_writing(self):
        before = self.grants()
        self.assertEqual(self.run_script("--check").returncode, 1)
        self.assertEqual(self.grants(), before)

    def test_grants_only_leaves_models_and_config_alone(self):
        self.assertEqual(self.run_script("--grants").returncode, 0)
        self.assertEqual(self.q("SELECT is_active FROM model WHERE id='chad-lite'"), [(0,)])
        self.assertNotIn(("chad", "*"), self.grants())

    def test_unregistered_preset_bases_become_hidden_public_rows(self):
        # Open WebUI denies a preset to non-admins when its base has no model row
        # (has_base_model_access): Chad Lite answered "Model not found" for TJ.
        self.assertEqual(self.run_script("--grants").returncode, 0)
        # The row stays active (an inactive base drops out of Open WebUI's model
        # list and the preset fails "Model not found") but hidden from the picker.
        self.assertEqual(self.q("SELECT base_model_id, is_active, meta FROM model WHERE id='x/y'"),
                         [(None, 1, '{"hidden": true}')])
        self.assertIn(("x/y", "*"), self.grants())
        # a disabled preset's base ("old") is left alone, and chad never gets a public base row
        self.assertEqual(self.q("SELECT id FROM model WHERE id IN ('old', 'chad') ORDER BY id"), [("chad",)])
        self.assertNotIn(("chad", "*"), self.grants())

    def test_an_existing_base_row_is_left_alone(self):
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO model VALUES ('x/y', NULL, 1, '{\"keep\": 1}', '{}', 5)")
        con.commit()
        con.close()
        self.run_script()
        self.assertEqual(self.q("SELECT is_active, meta, updated_at FROM model WHERE id='x/y'"), [(1, '{"keep": 1}', 5)])

    def test_an_inactive_base_row_of_an_active_preset_is_reactivated_hidden(self):
        # 2026-12-15: base rows registered inactive made every preset fail "Model not found".
        con = sqlite3.connect(self.db)
        con.execute("INSERT INTO model VALUES ('x/y', NULL, 0, '{\"keep\": 1}', '{}', 5)")
        con.commit()
        con.close()
        self.assertEqual(self.run_script("--grants").returncode, 0)
        row = self.q("SELECT is_active, meta FROM model WHERE id='x/y'")[0]
        self.assertEqual((row[0], json.loads(row[1])), (1, {"keep": 1, "hidden": True}))
        self.assertIn("changes=0", self.run_script("--grants").stdout)

    def test_a_model_based_on_itself_becomes_an_override(self):
        # Open WebUI skips a row whose base is its own id, so chad's operator
        # grants never applied and non-admins could not see chad.
        self.assertEqual(self.run_script("--grants").returncode, 0)
        self.assertEqual(self.q("SELECT base_model_id, is_active FROM model WHERE id='chad'"), [(None, 1)])
        self.assertIn(("chad", "u-op"), self.grants())

    def test_an_empty_allowlist_is_refused(self):
        self.creds.write_text("{}")
        before = self.grants()
        self.assertEqual(self.run_script().returncode, 2)
        self.assertEqual(self.grants(), before)


if __name__ == "__main__":
    unittest.main()
