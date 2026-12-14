// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0
//
// lib/health-checks.ts — when a Chad health command's output is worth a model
// call. Same limits as `chad-ops.sh doctor`.

/** `gbrain health` + `gbrain stats`: no score, an empty brain, or poor embed coverage. */
export function brainNotable(out: string): boolean {
  const coverage = out.match(/^Embed coverage:\s*([\d.]+)%/m);
  const pages = out.match(/^Pages:\s*(\d+)/m);
  return (
    !/^Health score:/m.test(out) || !(Number(pages?.[1]) > 0) || !(Number(coverage?.[1]) >= 90)
  );
}

/** Count of today's error events in the agent inbox. */
export function inboxNotable(out: string): boolean {
  return !/^\d+$/.test(out) || Number(out) > 50;
}

/** The report when the model gave no usable answer: what the checks said. */
export function plainSummary(notable: { name: string; exitCode: number; out: string }[]): string {
  const items = notable.map((r) => `${r.name} (exit ${r.exitCode}): ${r.out || "no output"}`);
  return `No usable model summary. Failing checks: ${items.join("; ")}`;
}
