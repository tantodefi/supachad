#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Cron wrapper for chad-upstream-sync.sh.
#
# chad-upstream-sync.sh calls `gh pr create`, which needs the REPO OWNER's token
# (tantodefi) — Chad's "Supachad" gh account is a limited collaborator and cannot
# create PRs. The owner's classic token lives in the macOS keychain (what git uses),
# so we pull it and export it as GH_TOKEN for this run only. See the
# feedback_github_owner_vs_chad_auth memory.
#
# Scheduled weekly by dev.nemoclaw.chad-upstream-sync.plist. The underlying script
# only opens a PR when origin/chad-dev is behind upstream/main, and NEVER auto-merges
# — a human reviews and merges. Safe to run unattended.

set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

tok="$(printf 'protocol=https\nhost=github.com\n\n' | git -C "$here/.." credential fill 2>/dev/null | grep '^password=' | cut -d= -f2- || true)"
if [ -z "$tok" ]; then
  echo "[upstream-sync-cron] ERROR: no owner GitHub token in keychain; cannot open PR" >&2
  exit 1
fi
export GH_TOKEN="$tok"

# Since 2026-12-07 upstream's `main` is an installer-only orphan branch. Our line
# continues on `v0` (`v1` is a rewrite with unrelated history).
export UPSTREAM_REF="${UPSTREAM_REF:-upstream/v0}"
# The pre-push checks compare with origin/v0 unless told the base; the fork only has chad-dev.
export GITHUB_BASE_REF="${GITHUB_BASE_REF:-chad-dev}"

# Run in a dedicated worktree, never in the working checkout: the sync script
# refuses a dirty tree (it skipped 2026-10-19 because a session had edits open)
# and `git checkout -b`s its sync branch, which would switch branches under
# whoever is working there. The worktree is reset to origin/chad-dev each run.
repo="$(cd "$here/.." && pwd)"
wt="${CHAD_UPSTREAM_SYNC_WORKTREE:-$HOME/.nemoclaw/worktrees/upstream-sync}"
git -C "$repo" fetch --quiet origin
if [ ! -e "$wt/.git" ]; then
  mkdir -p "$(dirname "$wt")"
  git -C "$repo" worktree add --quiet --detach "$wt" origin/chad-dev
fi
# Never discard work left in the worktree: on 2026-11-30 this reset wiped a
# staged, hand-resolved merge. Snapshot any changes (and an in-progress merge's
# second parent) to a rescue/ branch before resetting.
if [ -n "$(git -C "$wt" status --porcelain --untracked-files=all -- . ':!node_modules')" ]; then
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  git -C "$wt" add -A -- . ':!node_modules'
  tree="$(git -C "$wt" write-tree)"
  parents=(-p HEAD)
  mh="$(git -C "$wt" rev-parse -q --verify MERGE_HEAD || true)"
  [ -n "$mh" ] && parents+=(-p "$mh")
  snap="$(git -C "$wt" commit-tree "$tree" "${parents[@]}" -m "rescue: uncommitted upstream-sync worktree state before $ts reset")"
  git -C "$wt" branch "rescue/upstream-sync-$ts" "$snap"
  echo "[upstream-sync-cron] WARN: worktree was dirty; saved to rescue/upstream-sync-$ts ($snap)" >&2
fi
git -C "$wt" merge --abort 2>/dev/null || true
git -C "$wt" checkout --quiet --detach --force origin/chad-dev
git -C "$wt" clean -fdq -e node_modules
# Let the gate (make check) use the main checkout's installed dependencies.
[ -e "$wt/node_modules" ] || ln -s "$repo/node_modules" "$wt/node_modules"
# .gitignore's `node_modules/` only matches a directory; the symlink is a file.
ex="$(git -C "$wt" rev-parse --git-path info/exclude)"
grep -qx '/node_modules' "$ex" 2>/dev/null || echo '/node_modules' >>"$ex"
exec "$wt/scripts/chad-upstream-sync.sh" "$@"
