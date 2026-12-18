#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-full-backup.sh finds chad-memory-backup.sh when it runs from a copy with
# no sibling script (the installed ~/.nemoclaw/ops-bin copy), and stops before
# making a backup folder when it cannot find one.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else
  echo "  FAIL $1: got '$2', want '$3'"
  fail=1
fi; }

# An installed copy alone in its folder, like ops-bin.
mkdir -p "$tmp/ops-bin" "$tmp/source/scripts" "$tmp/empty" "$tmp/full" "$tmp/home"
cp "$here/chad-full-backup.sh" "$tmp/ops-bin/"
# A stub memory script in the "checkout" that records how it was called.
cat >"$tmp/source/scripts/chad-memory-backup.sh" <<STUB
echo "\$1" >>"$tmp/calls"
STUB
run() { HOME="$tmp/home" CHAD_FULL_BACKUP_ROOT="$tmp/full" bash "$tmp/ops-bin/chad-full-backup.sh" "$@" 2>&1; }

CHAD_SOURCE_DIR="$tmp/source" run recovery-check >/dev/null
check "installed copy falls back to the checkout's memory script" "$(cat "$tmp/calls" 2>/dev/null)" "status"

out=$(CHAD_SOURCE_DIR="$tmp/empty" run backup)
check "backup fails when no memory script is found" "$?" "1"
check "backup names the missing script" "$(echo "$out" | grep -c 'chad-memory-backup.sh not found')" "1"
check "backup makes no folder when it cannot start" "$(find "$tmp/full" -mindepth 1 | wc -l | tr -d ' ')" "0"

rm -f "$tmp/calls"
# shellcheck disable=SC2016 # $1 belongs to the stub script
printf 'echo "$1" >>"%s/calls"\n' "$tmp" >"$tmp/explicit.sh"
CHAD_SOURCE_DIR="$tmp/empty" CHAD_MEMORY_BACKUP_SCRIPT="$tmp/explicit.sh" run recovery-check >/dev/null
check "CHAD_MEMORY_BACKUP_SCRIPT still wins" "$(cat "$tmp/calls" 2>/dev/null)" "status"

[ "$fail" = 0 ] && echo "PASS chad-full-backup paths" || {
  echo "FAIL chad-full-backup paths"
  exit 1
}
