#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# OpenClaw's stock persona files must not replace the real ones (2026-12-18: an
# old full backup put stock files on the pod, recover kept them as "survived",
# and the next backup pushed them over chad-state). Everything runs on temp
# folders; the push, curl and ssh are stubs.
# shellcheck disable=SC2034,SC2317,SC2329 # used by the code under test
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else
  echo "  FAIL $1: got '$2', want '$3'"
  fail=1
fi; }

tpl="$tmp/pod/usr/local/lib/node_modules/openclaw/docs/reference/templates"
ws="$tmp/pod/sandbox/.openclaw/workspace"
state="$tmp/remote/repo-main"
mkdir -p "$tpl" "$ws/memory" "$state/workspace/memory" "$tmp/pod/tmp"
for f in SOUL IDENTITY USER TOOLS AGENTS HEARTBEAT; do
  printf -- '---\nsummary: "%s"\n---\n\n# %s\n\nstock\n\n---\n\nend\n' "$f" "$f" >"$tpl/$f.md"
done
stock() { printf '# %s\n\nstock\n\n---\n\nend\n' "$1"; } # what OpenClaw writes

# ── the backup never pushes a stock persona file ──
for f in SOUL IDENTITY USER TOOLS HEARTBEAT; do stock "$f" >"$ws/$f.md"; done
printf '# AGENTS\n\nstock\n\n---\n\nend\nplus one real line\n' >"$ws/AGENTS.md"
echo 'today' >"$ws/memory/today.md"
# Only the guard and the [workspace] loop: the whole script needs bash 4, and
# macOS has 3.2.
eval "$(sed -n '/^is_stock_persona() {/,/^}/p' "$here/chad-backup-to-github.sh")"
eval "backup() {
$(sed -n '/^# \[workspace\]/,/^done/p' "$here/chad-backup-to-github.sh")
}"
push_file() { echo "$2" >>"$tmp/puts"; }
WORKSPACE="$ws"
WORKSPACE_FILES=(SOUL.md USER.md IDENTITY.md AGENTS.md HEARTBEAT.md TOOLS.md MISSING.md)
warn() { echo "$*"; }
: >"$tmp/puts"
TEMPLATES="$tpl"
backup >"$tmp/backup.out"
pushed() { grep -c "^workspace/$1\$" "$tmp/puts"; }
for f in SOUL IDENTITY USER TOOLS; do check "stock $f.md is not pushed" "$(pushed "$f.md")" 0; done
check "and the log says so" "$(grep -c 'kept: workspace/.*stock template' "$tmp/backup.out")" 4
check "an edited template is pushed" "$(pushed AGENTS.md)" 1
check "stock HEARTBEAT.md is still pushed" "$(pushed HEARTBEAT.md)" 1
: >"$tmp/puts"
TEMPLATES="$tmp/no-templates"
backup >/dev/null
check "without templates to compare, files are pushed as before" "$(pushed SOUL.md)" 1

# ── recover swaps stock persona files for the chad-state copies ──
# The sandbox commands run here with their absolute paths moved under $tmp/pod.
eval "$(sed -n '/^cmd_restore_runtime() {/,/^}/p' "$here/chad-ops.sh")"
step() { :; }
dim() { :; }
ok() { echo "ok:$*"; }
warn() { echo "warn:$*"; }
moved() { printf '%s' "$1" | sed -E "s#(^|[ \"'=>])/(sandbox|tmp|usr)/#\1$tmp/pod/\2/#g"; }
sshp() { bash -c "$(moved "$1")" 2>/dev/null </dev/null; }
sshin() { bash -c "$(moved "$1")"; }
curl() { tar czf - -C "$tmp/remote" repo-main; }
HERE="$here" HOST_CREDS="$tmp/none"
fetch_state_file() { return 1; }
for f in SOUL IDENTITY USER; do echo "real $f" >"$state/workspace/$f.md"; done
stock TOOLS >"$state/workspace/TOOLS.md"
echo 'old agents' >"$state/workspace/AGENTS.md"
echo 'old note' >"$state/workspace/memory/today.md"
echo 'note' >"$state/workspace/memory/yesterday.md"
echo 'edited on the pod' >"$ws/USER.md"
out="$(cmd_restore_runtime 2>/dev/null)"
check "stock SOUL.md becomes the real one" "$(cat "$ws/SOUL.md")" "real SOUL"
check "stock IDENTITY.md becomes the real one" "$(cat "$ws/IDENTITY.md")" "real IDENTITY"
check "a live edit is kept" "$(cat "$ws/USER.md")" "edited on the pod"
check "an edited template is kept" "$(tail -1 "$ws/AGENTS.md")" "plus one real line"
check "stock in chad-state changes nothing" "$(cat "$ws/TOOLS.md")" "$(stock TOOLS)"
check "today's notes are kept" "$(cat "$ws/memory/today.md")" "today"
check "missing notes come back" "$(cat "$ws/memory/yesterday.md")" "note"
check "recover names the replaced files" "$(printf '%s\n' "$out" | grep -c 'chad-state copies: SOUL.md IDENTITY.md $')" 1
out="$(cmd_restore_runtime 2>/dev/null)"
check "a second run replaces nothing" "$(printf '%s\n' "$out" | grep -c 'replaced stock')" 0

exit "$fail"
