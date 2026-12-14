/** @jsxImportSource smithers-orchestrator */
// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0
//
// fail-only-report.jsx — run a set of Chad health commands and only spend an LLM
// turn when something failed/regressed. Green runs stay cheap and silent; red
// runs get a root-cause summary. Adapted from the Smithers fail-only-report
// example to Chad's router.
//
// The token-frugal reporting shape most Chad crons should adopt: deterministic
// command runs (compute) → notable-event gate → agent only on red.
//
// STATUS: scaffold — graph-validated; tune the command set + sink before cron.

import { createSmithers } from "smithers-orchestrator";
import { z } from "zod";
import { execSync } from "node:child_process";
import { pickAgent, pickFallback, taskOpts } from "../agents.js";
import { brainNotable, inboxNotable, plainSummary } from "../lib/health-checks.ts";

const DB = process.env.CHAD_FAILREPORT_DB || "./fail-only.db";
const POD = process.env.CHAD_POD_SSH || "openshell-chad";

// Health commands: nonzero exit OR `notable(output)` = worth a model call.
const CHECKS = [
  {
    name: "gbrain-health",
    cmd: `ssh -n -o ConnectTimeout=15 ${POD} '{ gbrain health; gbrain stats; } 2>&1 | grep -E "^(Health score|Embed coverage|Missing embeddings|Pages|Error)" | head -c 400'`,
    notable: brainNotable,
  },
  {
    name: "inbox-errors-today",
    cmd: `ssh -n -o ConnectTimeout=15 ${POD} 'f=/sandbox/.openclaw-data/state/agent-inbox.jsonl; test -r $f && grep "$(date -u +%Y-%m-%d)" $f | grep -c "\\"severity\\":\\"error\\"" || test -r $f'`,
    notable: inboxNotable,
  },
];

const schemas = {
  runs: z.object({ results: z.string(), notableCount: z.number() }), // results = JSON array
  report: z.object({ reported: z.boolean(), summary: z.string() }),
  // What the run concluded; fromModel is false when the model gave no usable answer.
  result: z.object({ fromModel: z.boolean(), summary: z.string() }),
};

const api = createSmithers(schemas, { dbPath: DB });
const { smithers, Workflow, Task, Sequence, outputs } = api;

function runChecks() {
  return CHECKS.map((c) => {
    let exitCode = 0,
      out = "";
    try {
      out = execSync(c.cmd, { encoding: "utf8", timeout: 90_000 }).trim();
    } catch (e) {
      exitCode = e.status ?? 1;
      out = String(e.stdout || e.message || "").trim();
    }
    const notable = exitCode !== 0 || c.notable(out);
    return { name: c.name, exitCode, out: out.slice(0, 400), notable };
  });
}

export const workflow = smithers((ctx) => {
  const runs = (ctx.outputs.runs ?? [])[0];
  const notable = runs ? JSON.parse(runs.results).filter((r) => r.notable) : [];
  return (
    <Workflow name="chad-fail-only-report">
      <Sequence>
        <Task id="runs" output={outputs.runs}>
          {() => {
            const results = runChecks();
            return {
              results: JSON.stringify(results),
              notableCount: results.filter((r) => r.notable).length,
            };
          }}
        </Task>

        {/* Only invoke the agent when there's something red — green stays silent
            (per-task skipIf; a `<Branch if={upstreamOutput}>` doesn't reopen). */}
        <Task
          id="report"
          skipIf={notable.length === 0}
          output={outputs.report}
          agent={pickAgent("summarize")}
          fallbackAgent={pickFallback("summarize")}
          {...taskOpts("summarize", { continueOnFail: true })}
        >
          {[
            "Chad health check found notable results. Give a one-paragraph root-cause summary and the single next command to run.",
            `Notable results (JSON): ${JSON.stringify(notable)}`,
            "Return JSON { reported: true, summary: string }.",
          ].join("\n\n")}
        </Task>

        {/* A bad model answer must not fail the report: record the raw results. */}
        <Task id="result" skipIf={notable.length === 0} output={outputs.result}>
          {() => {
            const summary = (ctx.outputs.report ?? [])[0]?.summary?.trim();
            return { fromModel: Boolean(summary), summary: summary || plainSummary(notable) };
          }}
        </Task>
      </Sequence>
    </Workflow>
  );
});

export default workflow;
