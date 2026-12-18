// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0
//
// Summarise a LanceDB directory without reading memory text. The backup job
// pipes this file into the sandbox's node:
//   node --input-type=module-typescript - <LanceDB module> <db dir>
// where <LanceDB module> is the @lancedb/lancedb package directory or, in the
// newer container layout, the plugin's lancedb-runtime.js (which exports
// loadLanceDbModule and resolves the bundled LanceDB itself).
// and it prints {"tables":N,"rows":N,"id_sha256":"<hex>"}. The hash covers
// each table name and its sorted row ids, so a restore can be checked against
// the backup by counts and ids alone. Read by scripts/chad-memory-backup.sh.
import { createHash } from "node:crypto";
import { createRequire } from "node:module";
import { pathToFileURL } from "node:url";

interface Table {
  countRows(): Promise<number>;
  query(): { select(cols: string[]): { toArray(): Promise<Array<{ id: unknown }>> } };
}
interface LanceDb {
  connect(
    dir: string,
  ): Promise<{ tableNames(): Promise<string[]>; openTable(name: string): Promise<Table> }>;
}
export interface Manifest {
  tables: number;
  rows: number;
  id_sha256: string;
}

export async function manifest(lancedb: LanceDb, dir: string): Promise<Manifest> {
  const db = await lancedb.connect(dir);
  const names = (await db.tableNames()).sort();
  const hash = createHash("sha256");
  let rows = 0;
  for (const name of names) {
    const table = await db.openTable(name);
    rows += await table.countRows();
    const ids = (await table.query().select(["id"]).toArray()).map((r) => String(r.id)).sort();
    hash.update(`${name}\0${ids.join("\n")}\0`);
  }
  return { tables: names.length, rows, id_sha256: hash.digest("hex") };
}

// A package directory is required; a .js/.mjs file is imported, and when it
// exports loadLanceDbModule (the plugin's runtime loader) that is called.
export async function loadLanceDb(
  mod: string,
  load: (spec: string) => Promise<Record<string, unknown>> = (spec) => import(spec),
): Promise<LanceDb> {
  if (!/\.m?js$/.test(mod)) return createRequire("/")(mod) as LanceDb;
  const m = await load(pathToFileURL(mod).href);
  const loader = m.loadLanceDbModule;
  return (typeof loader === "function" ? await loader() : m) as LanceDb;
}

// Run when piped in (`node … - <mod> <dir>`), not when imported by a test.
if (process.argv[1] === "-") {
  const [mod, dir] = process.argv.slice(2);
  loadLanceDb(mod)
    .then((lancedb) => manifest(lancedb, dir))
    .then((m) => console.log(JSON.stringify(m)))
    .catch((e: unknown) => {
      console.error(`manifest failed: ${String(e instanceof Error ? e.message : e).slice(0, 200)}`);
      process.exit(1);
    });
}
