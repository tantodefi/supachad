// SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// SPDX-License-Identifier: Apache-2.0

import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { readOnlyHookConfiguration } from "./read-only-config.mts";
import { executeValidationCommand, withValidationNodeHeap } from "./validation-command.mts";

type Execute = (command: string, args: string[]) => number;

type ValidatePrOptions = {
  includePrePush?: boolean;
};

/**
 * A fork's sync branch carries commits that upstream already published. Their
 * messages cannot be changed here, so only the branch's own commits are linted.
 * Returns undefined when nothing is inherited: lint the whole range as usual.
 */
function ownCommitsBesideUpstream(root: string, baseRef: string): string[] | undefined {
  const upstream = "refs/remotes/upstream/v0";
  const known = spawnSync("git", ["rev-parse", "--verify", "--quiet", `${upstream}^{commit}`], {
    cwd: root,
  });
  if (known.error || known.status !== 0) return undefined;
  const commits = (...exclude: string[]): string[] => {
    const result = spawnSync("git", ["rev-list", "--reverse", "HEAD", "--not", ...exclude], {
      cwd: root,
      encoding: "utf8",
    });
    if (result.error || result.status !== 0) throw new Error("Cannot list commits to lint");
    return result.stdout.split("\n").filter(Boolean);
  };
  const own = commits(baseRef, upstream);
  return own.length === commits(baseRef).length ? undefined : own;
}

function commitMessageChecks(root: string, baseRef: string, temporary: string): string[][] {
  const own = ownCommitsBesideUpstream(root, baseRef);
  if (own === undefined) return [["commitlint", "--from", baseRef, "--to", "HEAD"]];
  return own.map((commit) => {
    const message = spawnSync("git", ["show", "--no-patch", "--format=%B", commit], {
      cwd: root,
      encoding: "utf8",
    });
    if (message.error || message.status !== 0) throw new Error(`Cannot read commit ${commit}`);
    const file = path.join(temporary, `${commit}.txt`);
    writeFileSync(file, message.stdout);
    return ["commitlint", "--edit", file];
  });
}

export function validatePr(
  root: string,
  execute: Execute,
  options: ValidatePrOptions = {},
): number {
  const status = spawnSync("git", ["status", "--porcelain", "--untracked-files=all"], {
    cwd: root,
    encoding: "utf8",
  });
  if (status.error || status.status !== 0 || status.stdout.length !== 0)
    throw new Error("Commit all changes before publication validation");
  const baseBranch = process.env.GITHUB_BASE_REF?.trim() || "v0";
  const branchCheck = spawnSync("git", ["check-ref-format", `refs/heads/${baseBranch}`], {
    cwd: root,
  });
  if (branchCheck.error || branchCheck.status !== 0)
    throw new Error("Invalid publication base branch");
  const baseRef = `origin/${baseBranch}`;
  const temporary = mkdtempSync(path.join(os.tmpdir(), "nemoclaw-validation-"));
  try {
    const config = path.join(temporary, "hooks.yaml");
    writeFileSync(
      config,
      readOnlyHookConfiguration(readFileSync(path.join(root, ".pre-commit-config.yaml"), "utf8")),
    );
    const prek = ["prek", "--config", config, "run", "--from-ref", baseRef, "--to-ref", "HEAD"];
    const checks = [
      [...prek, "--stage", "pre-commit"],
      ...commitMessageChecks(root, baseRef, temporary),
    ];
    for (const args of checks) {
      const result = execute("npx", ["--no-install", ...args]);
      if (result !== 0) return result;
    }
    const preparations = [
      ["npm", ["run", "build:cli"]],
      ["npm", ["--prefix", "nemoclaw", "run", "build"]],
    ] as const;
    for (const [command, args] of preparations) {
      const result = execute(command, [...args]);
      if (result !== 0) return result;
    }
    if (options.includePrePush !== false) {
      const result = execute("npx", ["--no-install", ...prek, "--stage", "pre-push"]);
      if (result !== 0) return result;
    }
    const after = spawnSync("git", ["status", "--porcelain", "--untracked-files=all"], {
      cwd: root,
      encoding: "utf8",
    });
    if (after.error || after.status !== 0 || after.stdout.length !== 0)
      throw new Error("Validation changed repository files");
    return 0;
  } finally {
    rmSync(temporary, { recursive: true, force: true });
  }
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const arguments_ = process.argv.slice(2);
  if (arguments_.some((argument) => argument !== "--pre-push") || arguments_.length > 1)
    throw new Error("Expected no arguments or --pre-push");
  const root = path.resolve(import.meta.dirname, "../..");
  process.exitCode = validatePr(
    root,
    (command, args) => {
      // Prek 0.3.6 otherwise substitutes native fixers for the copy wrappers.
      const env = withValidationNodeHeap(
        args.at(-1) === "pre-commit" ? { ...process.env, PREK_NO_FAST_PATH: "1" } : process.env,
      );
      return executeValidationCommand(root, [command, ...args], env);
    },
    { includePrePush: arguments_[0] !== "--pre-push" },
  );
}
