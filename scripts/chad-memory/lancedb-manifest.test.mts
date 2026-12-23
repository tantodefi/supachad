// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0
//
// lancedb-manifest.mts: counts and an id hash, never row text; the hash
// changes when ids change; and it runs when piped to node the way the backup
// job sends it. `node --test scripts/chad-memory/lancedb-manifest.test.mts`.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, test } from "node:test";
import { fileURLToPath } from "node:url";
import { loadLanceDb, manifest } from "./lancedb-manifest.mts";

const here = fileURLToPath(new URL(".", import.meta.url));
const work = mkdtempSync(join(tmpdir(), "chad-manifest-"));
after(() => rmSync(work, { recursive: true, force: true }));

function fakeLance(tables: Record<string, Array<{ id: string; text: string }>>) {
  return {
    connect: async () => ({
      tableNames: async () => Object.keys(tables),
      openTable: async (name: string) => ({
        countRows: async () => tables[name].length,
        query: () => ({
          select: (cols: string[]) => ({
            toArray: async () =>
              tables[name].map(
                (r) => Object.fromEntries(cols.map((c) => [c, r[c as "id"]])) as { id: string },
              ),
          }),
        }),
      }),
    }),
  };
}

test("counts rows and hashes ids, never the text", async () => {
  const m = await manifest(
    fakeLance({
      memories: [
        { id: "b", text: "secret b" },
        { id: "a", text: "secret a" },
      ],
    }),
    "/x",
  );
  assert.equal(m.tables, 1);
  assert.equal(m.rows, 2);
  assert.match(m.id_sha256, /^[0-9a-f]{64}$/);
  assert.doesNotMatch(JSON.stringify(m), /secret/);
});

test("the hash ignores row order but not ids", async () => {
  const a = await manifest(
    fakeLance({
      memories: [
        { id: "a", text: "" },
        { id: "b", text: "" },
      ],
    }),
    "/x",
  );
  const b = await manifest(
    fakeLance({
      memories: [
        { id: "b", text: "" },
        { id: "a", text: "" },
      ],
    }),
    "/x",
  );
  const c = await manifest(
    fakeLance({
      memories: [
        { id: "a", text: "" },
        { id: "c", text: "" },
      ],
    }),
    "/x",
  );
  assert.equal(a.id_sha256, b.id_sha256);
  assert.notEqual(a.id_sha256, c.id_sha256);
});

test("runs when piped to node as the backup job sends it", () => {
  const mod = join(work, "fake-lancedb.cjs");
  writeFileSync(
    mod,
    `module.exports = { connect: async () => ({ tableNames: async () => ["memories"],
      openTable: async () => ({ countRows: async () => 1,
        query: () => ({ select: () => ({ toArray: async () => [{ id: "z" }] }) }) }) }) };`,
  );
  const r = spawnSync(process.execPath, ["--input-type=module-typescript", "-", mod, "/db"], {
    input: readFileSync(join(here, "lancedb-manifest.mts")),
    encoding: "utf8",
  });
  assert.equal(r.status, 0, r.stderr);
  const out = JSON.parse(r.stdout.trim().split("\n").pop() ?? "{}");
  assert.equal(out.rows, 1);
});

test("a runtime .js that exports loadLanceDbModule is called for LanceDB", async () => {
  const lance = fakeLance({ memories: [{ id: "a", text: "" }] });
  let seen = "";
  const db = await loadLanceDb("/opt/x/memory-lancedb/lancedb-runtime.js", async (spec) => {
    seen = spec;
    return { loadLanceDbModule: async () => lance };
  });
  assert.equal(seen, "file:///opt/x/memory-lancedb/lancedb-runtime.js");
  assert.equal((await manifest(db, "/x")).rows, 1);
});

test("a .js module without the loader is used as LanceDB itself", async () => {
  const lance = fakeLance({ t: [] });
  const db = await loadLanceDb(
    "/opt/lance.mjs",
    async () => lance as unknown as Record<string, unknown>,
  );
  assert.equal(db, lance);
});
