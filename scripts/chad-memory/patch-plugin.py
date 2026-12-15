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

Prints "patched" when the file is (or already was) good. If the plugin no
longer looks as expected, it says so, changes nothing and exits 1.
"""

import os
import sys
import tempfile

DEFAULT = "/usr/local/lib/node_modules/openclaw/dist/extensions/memory-lancedb/index.js"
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


def main() -> int:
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
