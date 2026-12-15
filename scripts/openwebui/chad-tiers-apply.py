#!/usr/bin/env python3
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-tiers-apply — enforce the OpenWebUI side of the two-tier model. Idempotent.
#
#   chad       the shared agent (gbrain, tools, operator context). Visible ONLY to
#              the operators in CHAD_OPERATOR_ALLOWLIST; the shim gate is the
#              server-side backstop. OpenWebUI memory is OFF for it, so no user's
#              OWUI memories are injected into (or reviewed by) the shared agent.
#   chad-lite  every other account's own assistant: public, the default + pinned
#              model, with OpenWebUI per-user memory (each account's memories are
#              its own). Free and paid signups both land here.
#   others     the curated open models: public.
#   terminals  the Docker Terminal + Browser VM (a root shell on the internal
#              network that can reach the chad shim) — operators only. The
#              injected terminal UI (vm-panel.js) shows only when the server
#              lists a terminal for the user, so this also hides the hover bar.
#
# Model visibility needs BYPASS_MODEL_ACCESS_CONTROL=False on the container (see
# docker-compose.yml). Grants are applied first, so flipping it never hides
# anything that should stay visible.
#
# Usage: chad-tiers-apply.py            apply everything
#        chad-tiers-apply.py --grants   only ensure model grants (nvidia-liveness
#                                       runs this so newly curated rows are public)
#        chad-tiers-apply.py --check    report drift, change nothing (exit 1 on drift)
#
# Env: WEBUI_DB (default ~/.nemoclaw/openwebui/data/webui.db),
#      CHAD_HOST_CREDS (default ~/.nemoclaw/credentials.json)

import json
import os
import sqlite3
import sys
import time
import uuid
from pathlib import Path

WEBUI_DB = Path(os.environ.get("WEBUI_DB", Path.home() / ".nemoclaw/openwebui/data/webui.db"))
CREDS = Path(os.environ.get("CHAD_HOST_CREDS", Path.home() / ".nemoclaw/credentials.json"))

AGENT = "chad"
LITE = "chad-lite"
# NVIDIA-hosted (OWUI's NVIDIA connection uses the separate public key, so
# signups never spend Chad's quota). Lightning is a reasoning model; the
# template kwarg keeps its thinking out of the reply.
LITE_BASE = "nvidia/nemotron-3.5-lightning-30b-a3b"
LITE_CUSTOM_PARAMS = {"chat_template_kwargs": {"enable_thinking": False}}
LITE_SYSTEM = (
    "You are Chad Lite, this user's own assistant on supachad. You are separate from "
    "the operators' Chad agent: you have no access to private files, calendars, email, "
    "or anyone else's data or chats. You do remember what this user chooses to share "
    "with you across chats (their personal memory, which only they can see and edit "
    "under Settings > Personalization). Use web search when a question needs current "
    "facts, and cite what you use. When a request matches one of your skills (writing, "
    "summarizing, research, planning, tutoring, workouts), open that skill first and follow "
    "it. Be direct, honest and useful."
)
LITE_DESCRIPTION = (
    "Your own assistant — NVIDIA Nemotron 3.5 Lightning with web search and a "
    "personal memory only you can see. Separate from the operators' Chad agent."
)


def operators() -> list[str]:
    raw = json.loads(CREDS.read_text()).get("CHAD_OPERATOR_ALLOWLIST", [])
    items = raw if isinstance(raw, list) else str(raw).split(",")
    return sorted({e.strip().lower() for e in items if e and "@" in e})


def now() -> int:
    return int(time.time())


class Tiers:
    def __init__(self, con: sqlite3.Connection, check: bool):
        self.con, self.check, self.drift = con, check, []

    def change(self, what: str, sql: str, args: tuple = ()) -> None:
        self.drift.append(what)
        if not self.check:
            self.con.execute(sql, args)

    def base_rows(self, owner: str) -> None:
        # Open WebUI checks read access at every hop of a preset's base_model_id
        # chain, and treats a base with no model row as admin-only. So a public
        # preset on an unregistered NVIDIA base answers "Model not found" for
        # every non-admin (Chad Lite and the curated presets, 2026-12-14). Register
        # each such base as a row: grants() below makes it public like every
        # other row. The row must stay active: chat_completion answers "Model not
        # found" when a preset's base is missing from the live model list, and an
        # inactive base-override row removes it (2026-12-15). meta.hidden keeps
        # the raw model out of the picker while presets still route to it.
        cols = {r[1] for r in self.con.execute("PRAGMA table_info(model)")}
        have = {r[0]: (r[1], r[2]) for r in self.con.execute("SELECT id, is_active, meta FROM model")}
        bases = {r[0] for r in self.con.execute(
            "SELECT DISTINCT base_model_id FROM model WHERE is_active = 1 "
            "AND base_model_id IS NOT NULL AND base_model_id != '' AND base_model_id != id")}
        for base in sorted(bases - {AGENT}):
            if base in have:
                active, raw = have[base]
                if active:
                    continue
                meta = json.loads(raw or "{}") or {}
                meta["hidden"] = True
                self.change(f"activate hidden base model {base}",
                            "UPDATE model SET is_active=1, meta=?, updated_at=? WHERE id=?",
                            (json.dumps(meta), now(), base))
                continue
            row = {"id": base, "base_model_id": None, "is_active": 1, "meta": json.dumps({"hidden": True}),
                   "params": "{}", "updated_at": now(), "created_at": now(), "user_id": owner, "name": base}
            row = {k: v for k, v in row.items() if k in cols}
            self.change(f"register hidden base model {base}",
                        f"INSERT INTO model ({', '.join(row)}) VALUES ({', '.join('?' for _ in row)})",
                        tuple(row.values()))

    def self_bases(self) -> None:
        # A row whose base_model_id is its own id is skipped when Open WebUI
        # builds its model list (the id already exists as a base model), so its
        # access grants never apply and non-admins can't see it. That hid
        # "chad" from every operator but the admin. An override of a base model
        # has base_model_id NULL.
        for (mid,) in self.con.execute("SELECT id FROM model WHERE is_active = 1 AND base_model_id = id").fetchall():
            self.change(f"{mid} base -> none (override of the {mid} base model)",
                        "UPDATE model SET base_model_id=NULL, updated_at=? WHERE id=?", (now(), mid))

    def grants(self, op_ids: list[str]) -> None:
        rows = self.con.execute(
            "SELECT resource_id, principal_type, principal_id FROM access_grant "
            "WHERE resource_type = 'model' AND permission = 'read'"
        ).fetchall()
        have = {(r, t, p) for r, t, p in rows}
        for (mid,) in self.con.execute("SELECT id FROM model"):
            if mid == AGENT:
                continue
            if (mid, "user", "*") not in have:
                self.change(f"grant public read on {mid}", "INSERT INTO access_grant VALUES (?,?,?,?,?,?,?)",
                            (str(uuid.uuid4()), "model", mid, "user", "*", "read", now()))
        if (AGENT, "user", "*") in have:
            self.change(f"revoke public read on {AGENT}",
                        "DELETE FROM access_grant WHERE resource_type='model' AND resource_id=? AND principal_type='user' AND principal_id='*'",
                        (AGENT,))
        for uid in op_ids:
            if (AGENT, "user", uid) not in have:
                self.change(f"grant {AGENT} to operator {uid}", "INSERT INTO access_grant VALUES (?,?,?,?,?,?,?)",
                            (str(uuid.uuid4()), "model", AGENT, "user", uid, "read", now()))

    def model(self, mid: str, active: int | None = None, memory: bool | None = None,
              system: str | None = None, description: str | None = None,
              base: str | None = None, custom_params: dict | None = None) -> None:
        row = self.con.execute("SELECT is_active, meta, params, base_model_id FROM model WHERE id = ?", (mid,)).fetchone()
        if not row:
            self.drift.append(f"model {mid} missing (run chad-provision-tier0.sh)")
            return
        is_active, meta, params = row[0], json.loads(row[1] or "{}"), json.loads(row[2] or "{}")
        if base is not None and row[3] != base:
            self.change(f"{mid} base -> {base}", "UPDATE model SET base_model_id=?, updated_at=? WHERE id=?",
                        (base, now(), mid))
        if active is not None and is_active != active:
            self.change(f"{mid} is_active -> {active}", "UPDATE model SET is_active=?, updated_at=? WHERE id=?",
                        (active, now(), mid))
        new_meta, new_params = json.loads(json.dumps(meta)), dict(params)
        if memory is not None:
            new_meta.setdefault("capabilities", {})["memory"] = memory
        if description is not None:
            new_meta["description"] = description
        if system is not None:
            new_params["system"] = system
        if custom_params is not None:
            new_params["custom_params"] = custom_params
        if new_meta != meta or new_params != params:
            self.change(f"{mid} meta/params", "UPDATE model SET meta=?, params=?, updated_at=? WHERE id=?",
                        (json.dumps(new_meta), json.dumps(new_params), now(), mid))

    def config(self, key: str, value) -> None:
        row = self.con.execute("SELECT value FROM config WHERE key = ?", (key,)).fetchone()
        if row and json.loads(row[0]) == value:
            return
        if row:
            self.change(f"config {key} -> {value!r}", "UPDATE config SET value=?, updated_at=? WHERE key=?",
                        (json.dumps(value), now(), key))
        else:
            self.change(f"config {key} -> {value!r}", "INSERT INTO config (key, value, updated_at) VALUES (?,?,?)",
                        (key, json.dumps(value), now()))

    def terminals(self, op_ids: list[str]) -> None:
        row = self.con.execute("SELECT value FROM config WHERE key = 'terminal_server.connections'").fetchone()
        conns = json.loads(row[0]) if row else []
        want = [{"permission": "read", "principal_type": "user", "principal_id": u} for u in sorted(op_ids)]
        changed = False
        for c in conns:
            cur = sorted(((g.get("principal_type"), g.get("principal_id")) for g in (c.get("config") or {}).get("access_grants") or []))
            if cur != sorted(("user", u) for u in op_ids):
                c.setdefault("config", {})["access_grants"] = want
                changed = True
                self.drift.append(f"terminal {c.get('id')} -> operators only")
        if changed and not self.check:
            self.con.execute("UPDATE config SET value=?, updated_at=? WHERE key='terminal_server.connections'",
                             (json.dumps(conns), now()))

    def operator_pins(self, op_ids: list[str]) -> None:
        # Operators keep Chad as their pinned/default model; the site default is chad-lite.
        for uid in op_ids:
            (raw,) = self.con.execute("SELECT settings FROM user WHERE id = ?", (uid,)).fetchone()
            s = json.loads(raw or "{}") or {}
            ui = s.setdefault("ui", {})
            if ui.get("pinnedModels") is None:
                ui["pinnedModels"] = [AGENT, LITE]
                self.change(f"pin {AGENT} for operator {uid}", "UPDATE user SET settings=? WHERE id=?",
                            (json.dumps(s), uid))


def main() -> int:
    check = "--check" in sys.argv
    grants_only = "--grants" in sys.argv
    con = sqlite3.connect(str(WEBUI_DB), timeout=30)
    emails = operators()
    if not emails:
        print("error: CHAD_OPERATOR_ALLOWLIST is empty — refusing (would hide chad from everyone)", file=sys.stderr)
        return 2
    marks = ",".join("?" for _ in emails)
    op_ids = [r[0] for r in con.execute(f"SELECT id FROM user WHERE lower(email) IN ({marks})", emails)]
    t = Tiers(con, check)
    user_cols = {r[1] for r in con.execute("PRAGMA table_info(user)")}
    admin = con.execute("SELECT id FROM user WHERE role = 'admin' ORDER BY created_at LIMIT 1").fetchone() \
        if {"role", "created_at"} <= user_cols else None
    if not grants_only:
        t.model(AGENT, memory=False)
        t.model(LITE, active=1, memory=True, system=LITE_SYSTEM, description=LITE_DESCRIPTION,
                base=LITE_BASE, custom_params=LITE_CUSTOM_PARAMS)
    t.self_bases()
    t.base_rows(admin[0] if admin else (op_ids[0] if op_ids else ""))
    t.grants(op_ids)
    if not grants_only:
        t.config("ui.default_models", LITE)
        t.config("ui.default_pinned_models", LITE)
        t.config("memories.background_review.enable", True)
        t.operator_pins(op_ids)
        t.terminals(op_ids)
    if not check:
        con.commit()
    con.close()
    for d in t.drift:
        print(("DRIFT " if check else "applied ") + d)
    print(f"[chad-tiers] operators={len(op_ids)}/{len(emails)} changes={len(t.drift)}{' (check only)' if check else ''}")
    return 1 if (check and t.drift) else 0


if __name__ == "__main__":
    sys.exit(main())
