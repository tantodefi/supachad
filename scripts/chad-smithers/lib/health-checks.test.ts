// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0
//
// lib/health-checks.test.ts — `node --test lib/health-checks.test.ts`

import assert from "node:assert/strict";
import { test } from "node:test";
import { brainNotable, inboxNotable, plainSummary } from "./health-checks.ts";

const brain = (coverage: string, pages: number) =>
  `Health score: 8/10\nEmbed coverage: ${coverage}%\nMissing embeddings: 0\nPages: ${pages}`;

test("a healthy brain is quiet, including 100.0% coverage", () => {
  assert.equal(brainNotable(brain("100.0", 2501)), false);
});

test("an empty, unembedded or unanswering brain is notable", () => {
  assert.equal(brainNotable(brain("0.0", 2501)), true);
  assert.equal(brainNotable(brain("100.0", 0)), true);
  assert.equal(brainNotable("Error [unknown_command]: Unknown command: get-health"), true);
  assert.equal(brainNotable(""), true);
});

test("the inbox is notable above 50 errors or without a count", () => {
  assert.equal(inboxNotable("50"), false);
  assert.equal(inboxNotable("51"), true);
  assert.equal(inboxNotable(""), true);
});

test("the plain summary names each failing check", () => {
  const s = plainSummary([{ name: "brain", exitCode: 255, out: "" }]);
  assert.match(s, /brain \(exit 255\): no output/);
});
