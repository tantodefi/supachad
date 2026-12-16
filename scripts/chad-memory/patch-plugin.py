#!/usr/bin/env python3
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
"""Patch OpenClaw's memory-lancedb plugin so Chad's chats are saved and recalled.

Runs as root in the sandbox (chad-ops memory-register pipes it in). Two parts:

* nemotron-3.5-embed-* rejects requests without input_type, and the plugin has
  no setting for it. "query" for stores and lookups alike, as newer versions do.
* Capture only keeps user messages under 500 characters. Chats from Open WebUI
  arrive behind ~4 KB of operator context (chad-shim), and once one memory
  exists every message also starts with the recalled-memories block, which the
  plugin skips. So nothing was ever saved. Look at what the person typed
  instead, for capture and for the recall query. Memories are labelled with the
  operator, and automatic recall leaves out those of other operators.

Two layouts:

* OpenClaw 2026.4.x bundles the plugin as one file (MEMORY_PLUGIN_FILE,
  default DEFAULT below).
* From 2026.10 it is the separate @openclaw/memory-lancedb package, split into
  dist/embeddings.js, dist/auto-recall.js and dist/index.js (MEMORY_PLUGIN_DIR,
  default DEFAULT_DIR, where chad-ops memory-register installs it). The new
  plugin already captures later messages once and tells questions from facts
  less often, so only the input_type and operator parts are ported, plus the
  question and cron filters.

Prints "patched" when the plugin is (or already was) good. If it no longer
looks as expected, it says so, changes nothing and exits 1.
"""

import os
import sys
import tempfile

DEFAULT = "/usr/local/lib/node_modules/openclaw/dist/extensions/memory-lancedb/index.js"
DEFAULT_DIR = "/usr/local/lib/chad-plugins/memory-lancedb/node_modules/@openclaw/memory-lancedb/dist"
MARK = "/* nemoclaw: operator-aware memory */"

HELPERS = (
    MARK
    + r"""
function unwrapMessage(raw) {
	const text = raw.replace(/^\s*<relevant-memories>[\s\S]*?<\/relevant-memories>\s*/, "");
	const end = /^(?:\[[^\]\n]*\] )?\[operator: /.test(text) && /\n\[end operator context: ([a-z0-9._-]+)\]\n/.exec(text);
	return end ? { text: text.slice(end.index + end[0].length).trim(), operator: end[1] } : { text, operator: "" };
}
function memoryOperator(text) {
	return /^\[operator ([a-z0-9._-]+)\] /.exec(text)?.[1] ?? "";
}
"""
)

EMBED = (
    "\t\tensureGlobalUndiciEnvProxyDispatcher();\n\t\treturn (await this.client.embeddings",
    '\t\tif (this.model.includes("nemotron-3.5-embed")) params.input_type = "query";\n'
    "\t\tensureGlobalUndiciEnvProxyDispatcher();\n\t\treturn (await this.client.embeddings",
)

MEMORY = [
    ("const MEMORY_TRIGGERS = [", HELPERS + "const MEMORY_TRIGGERS = ["),
    (
        "const vector = await embeddings.embed(event.prompt);\n"
        "\t\t\t\tconst results = await db.search(vector, 3, .3);",
        "const asked = unwrapMessage(event.prompt);\n"
        "\t\t\t\tif (asked.text.length < 5) return;\n"
        "\t\t\t\tconst vector = await embeddings.embed(asked.text);\n"
        "\t\t\t\tconst results = (await db.search(vector, asked.operator ? 20 : 3, .3)).filter((r) => {\n"
        "\t\t\t\t\tconst owner = memoryOperator(r.entry.text);\n"
        "\t\t\t\t\treturn !asked.operator || !owner || owner === asked.operator;\n"
        "\t\t\t\t}).slice(0, 3);",
    ),
    # The triggers also match questions ("what is my ..."), which are not facts.
    (
        "const toCapture = texts.filter((text) => text && "
        "shouldCapture(text, { maxChars: currentCfg.captureMaxChars }));",
        "const toCapture = texts.map(unwrapMessage).filter(({ text }) => text && "
        '!text.startsWith("[cron:") && !/^[^.!\\n]*\\?/.test(text) && shouldCapture(text, { maxChars: currentCfg.captureMaxChars }));',
    ),
    # event.messages is the whole chat: the first three would hide all later ones.
    ("for (const text of toCapture.slice(0, 3)) {", "for (const { text, operator } of toCapture.slice(-3)) {"),
    (
        "if ((await db.search(vector, 1, .95)).length > 0) continue;\n"
        "\t\t\t\t\tawait db.store({\n\t\t\t\t\t\ttext,",
        "if ((await db.search(vector, 5, .95)).some((r) => memoryOperator(r.entry.text) === operator)) continue;\n"
        "\t\t\t\t\tawait db.store({\n"
        "\t\t\t\t\t\ttext: operator ? `[operator ${operator}] ${text}` : text,",
    ),
]


def patch(src: str) -> str:
    """Return the patched source; raise ValueError if an edit does not fit."""
    edits = [] if "params.input_type" in src else [EMBED]
    if MARK not in src:
        edits += MEMORY
    for old, new in edits:
        if src.count(old) != 1:
            raise ValueError(f"plugin changed, cannot find: {old.strip().splitlines()[0][:70]}")
        src = src.replace(old, new)
    return src


# ── 2026.10 split layout ──────────────────────────────────────────────────
SPLIT_EMBED = (
    '\t\tensureGlobalUndiciEnvProxyDispatcher();\n\t\treturn await (await this.clientPromise).post("/embeddings", {',
    '\t\tif (this.model.includes("nemotron-3.5-embed")) params.input_type = "query";\n'
    '\t\tensureGlobalUndiciEnvProxyDispatcher();\n\t\treturn await (await this.clientPromise).post("/embeddings", {',
)

SPLIT_RECALL = [
    ("//#region extensions/memory-lancedb/auto-recall.ts\n", HELPERS + "//#region extensions/memory-lancedb/auto-recall.ts\n"),
    (
        "const recallQuery = normalizeRecallQuery(dropMediaNoteLines(event.prompt), recallMaxChars);",
        "const asked = unwrapMessage(event.prompt);\n"
        "\t\t\tconst recallQuery = normalizeRecallQuery(dropMediaNoteLines(asked.text), recallMaxChars);",
    ),
    (
        "params.db.search(agentId, vector, AUTO_RECALL_OVERFETCH_LIMIT, .3, { timeoutMs })",
        "params.db.search(agentId, vector, asked.operator ? 20 : AUTO_RECALL_OVERFETCH_LIMIT, .3, { timeoutMs })",
    ),
    (
        "const cleanResults = cleanMemorySearchResults(recall.value).map(({ entry }) => entry).slice(0, AUTO_RECALL_RESULT_CAP);",
        "const cleanResults = cleanMemorySearchResults(recall.value).map(({ entry }) => entry).filter((entry) => {\n"
        "\t\t\t\tconst owner = memoryOperator(entry.text);\n"
        "\t\t\t\treturn !asked.operator || !owner || owner === asked.operator;\n"
        "\t\t\t}).slice(0, AUTO_RECALL_RESULT_CAP);",
    ),
]

SPLIT_CAPTURE = [
    ("//#region extensions/memory-lancedb/index.ts\n", HELPERS + "//#region extensions/memory-lancedb/index.ts\n"),
    # The person's words only, without Open WebUI's operator context; no
    # questions, no cron prompts.
    (
        "const sanitized = sanitizeForMemoryCapture(text);\n"
        "\t\t\t\t\t\t\t\tif (!sanitized || !shouldCapture(sanitized, {",
        "const { text: typed, operator } = unwrapMessage(text);\n"
        "\t\t\t\t\t\t\t\tconst sanitized = typed.startsWith(\"[cron:\") ? \"\" : sanitizeForMemoryCapture(typed);\n"
        "\t\t\t\t\t\t\t\tif (!sanitized || /^[^.!\\n]*\\?/.test(sanitized) || !shouldCapture(sanitized, {",
    ),
    # The same fact from another operator is a different memory.
    (
        "const existing = await findCleanDuplicateMemory(db, agentId, vector);",
        "const existing = (await db.search(agentId, vector, 5, .95)).some((r) => memoryOperator(r.entry.text) === operator);",
    ),
    ("\t\t\t\t\t\t\t\t\t\t\ttext: sanitized,\n", "\t\t\t\t\t\t\t\t\t\t\ttext: operator ? `[operator ${operator}] ${sanitized}` : sanitized,\n"),
]

SPLIT_FILES = {"embeddings.js": None, "auto-recall.js": SPLIT_RECALL, "index.js": SPLIT_CAPTURE}


def patch_split(files: dict) -> dict:
    """Patch {name: source} for the 2026.10 layout; raise ValueError if an edit does not fit."""
    out = {}
    for name, edits in SPLIT_FILES.items():
        src = files[name]
        if name == "embeddings.js":
            todo = [] if "params.input_type" in src else [SPLIT_EMBED]
        else:
            todo = [] if MARK in src else edits
        for old, new in todo:
            if src.count(old) != 1:
                raise ValueError(f"plugin changed, cannot find in {name}: {old.strip().splitlines()[0][:70]}")
            src = src.replace(old, new)
        out[name] = src
    return out


def write_atomic(path: str, text: str) -> None:
    mode = os.stat(path).st_mode & 0o777
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path))
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(text)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def main_split(d: str) -> int:
    try:
        files = {}
        for name in SPLIT_FILES:
            with open(os.path.join(d, name), encoding="utf-8") as fh:
                files[name] = fh.read()
        out = patch_split(files)  # all edits checked before any file is written
        for name, text in out.items():
            if text != files[name]:
                write_atomic(os.path.join(d, name), text)
    except (OSError, ValueError) as e:
        print(f"not patched: {e}")
        return 1
    print("patched")
    return 0


def main() -> int:
    d = os.environ.get("MEMORY_PLUGIN_DIR")
    if d or ("MEMORY_PLUGIN_FILE" not in os.environ and not os.path.exists(DEFAULT)):
        return main_split(d or DEFAULT_DIR)
    path = os.environ.get("MEMORY_PLUGIN_FILE", DEFAULT)
    try:
        with open(path, encoding="utf-8") as fh:
            src = fh.read()
        out = patch(src)
        if out != src:
            mode = os.stat(path).st_mode & 0o777
            fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path))
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(out)
            os.chmod(tmp, mode)
            os.replace(tmp, path)
    except (OSError, ValueError) as e:
        print(f"not patched: {e}")
        return 1
    print("patched")
    return 0


if __name__ == "__main__":
    sys.exit(main())
