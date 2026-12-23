// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

import assert from "node:assert/strict";
import { test } from "node:test";
import { createMcpHandler } from "@modelcontextprotocol/server";
import { authorize, tokenMatches } from "../src/auth.ts";
import { buildServer } from "../src/server.ts";
import { DOC, KEY, PRIVATE, SHEET, fakeGoogle } from "./fake-google.ts";

const TOKEN = "test-token-0123456789abcdef";

async function rpc(method: string, params: Record<string, unknown> = {}, key = KEY) {
  const handler = createMcpHandler(() => buildServer(fakeGoogle(), key));
  const res = await handler.fetch(
    new Request("http://localhost/mcp", {
      method: "POST",
      headers: {
        "content-type": "application/json",
        accept: "application/json, text/event-stream",
        "mcp-protocol-version": "2025-06-18",
      },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
    }),
  );
  const text = await res.text();
  const json = text.trim().startsWith("{")
    ? JSON.parse(text)
    : JSON.parse(
        text
          .split("\n")
          .find((l) => l.startsWith("data: "))!
          .slice(6),
      );
  return json;
}

test("lists exactly the five read-only tools", async () => {
  const out = await rpc("tools/list");
  const tools = out.result.tools as { name: string; annotations?: { readOnlyHint?: boolean } }[];
  assert.deepEqual(tools.map((t) => t.name).sort(), [
    "google_doc_outline",
    "google_doc_section",
    "google_sheet_query",
    "google_sheet_schema",
    "google_sheet_tabs",
  ]);
  assert.ok(tools.every((t) => t.annotations?.readOnlyHint === true));
});

test("tools/call returns text and marks reader errors as isError without the key", async () => {
  const ok = await rpc("tools/call", {
    name: "google_sheet_query",
    arguments: { link: SHEET, query: "select A, B limit 3" },
  });
  assert.match(ok.result.content[0].text, /\| Name \| Score \|/);
  const tabs = await rpc("tools/call", { name: "google_sheet_tabs", arguments: { link: SHEET } });
  assert.match(tabs.result.content[0].text, /Class Data \(gid 0\)/);
  const noKey = await rpc(
    "tools/call",
    { name: "google_sheet_tabs", arguments: { link: SHEET } },
    "",
  );
  assert.match(noKey.result.content[0].text, /no Google API key.*gid 0/);
  const outline = await rpc("tools/call", { name: "google_doc_outline", arguments: { link: DOC } });
  assert.match(outline.result.content[0].text, /Overview/);
  const bad = await rpc("tools/call", {
    name: "google_sheet_query",
    arguments: { link: SHEET, query: "selec x" },
  });
  assert.equal(bad.result.isError, true);
  assert.ok(!JSON.stringify(bad).includes(KEY));
  const priv = await rpc("tools/call", {
    name: "google_sheet_schema",
    arguments: { link: PRIVATE },
  });
  assert.match(priv.result.content[0].text, /Anyone with the link/);
});

test("bearer check: missing, wrong and right token; unconfigured server", async () => {
  const req = (h?: string) =>
    new Request("http://x/mcp", { method: "POST", headers: h ? { authorization: h } : {} });
  const env = { MCP_BEARER_TOKEN: TOKEN };
  assert.equal((await authorize(req(), env))?.status, 401);
  assert.equal((await authorize(req("Bearer wrong"), env))?.status, 401);
  assert.equal((await authorize(req(`Basic ${TOKEN}`), env))?.status, 401);
  assert.equal(await authorize(req(`Bearer ${TOKEN}`), env), null);
  assert.equal(await authorize(req(`bearer ${TOKEN}`), env), null);
  assert.equal((await authorize(req(`Bearer ${TOKEN}`), {}))?.status, 503);
  assert.equal((await authorize(req("Bearer short"), { MCP_BEARER_TOKEN: "short" }))?.status, 503);
  assert.equal(await tokenMatches("a", "a"), true);
  assert.equal(await tokenMatches("a", "b"), false);
});
