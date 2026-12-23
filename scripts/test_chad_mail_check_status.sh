#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-mail-check must report a Proton failure (exit 2, a FAILED line, the
# status file) instead of passing the error off as an empty inbox, note a
# failure in memory once rather than every sweep, note the recovery, and keep
# empty-inbox sweeps out of memory. Runs the real script with a stub proton-tool.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { # check LABEL STATUS
  if [ "$2" -eq 0 ]; then echo "  ok   $1"; else
    echo "  FAIL $1"
    fail=1
  fi
}

cat >"$tmp/proton-tool" <<'STUB'
#!/bin/sh
case "$STUB_MODE" in
  outdated)
    echo "ERROR RESTY 422 POST https://mail-api.proton.me/auth/v4/info: This web page is out of date (Code=5003, Status=422)"
    exit 1 ;;
  proxydeny)
    echo 'ERROR RESTY Post "https://mail-api.proton.me/auth/v4/refresh": Forbidden'
    exit 1 ;;
  empty) [ "$1" = mail ] && echo "No unread messages in inbox." || echo "No sent messages." ;;
  unread)
    if [ "$1" = mail ]; then
      printf 'Inbox (1 unread messages, showing 1 newest):\n\n[1] Hello\n    From:    A <a@example.com>\n    ID:      abc\n'
    else echo "No sent messages."; fi ;;
esac
STUB
chmod +x "$tmp/proton-tool"
echo '{"remaining_tokens": 500000}' >"$tmp/budget.json"
mem="$tmp/memory.md"
: >"$mem"
status="$tmp/state/email-status.json"

run() { # run MODE: sets out and rc
  out="$(STUB_MODE="$1" CHAD_PROTON_TOOL="$tmp/proton-tool" CHAD_MEMORY_FILE="$mem" \
    CHAD_WORKSPACE_STATE="$tmp/state" CHAD_BUDGET_FILE="$tmp/budget.json" \
    CHAD_PROFILES_FILE=/nonexistent bash "$here/chad-cron-wrappers/chad-mail-check" 2>&1)"
  rc=$?
}
field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$status" "$1"; }

echo "Proton rejects the client:"
run outdated
check "exits 2" "$([ "$rc" -eq 2 ] && echo 0 || echo 1)"
check "prints a FAILED line naming Code 5003" "$(echo "$out" | grep -q '^chad-mail-check: FAILED .*5003' && echo 0 || echo 1)"
check "status file says not ok" "$([ "$(field ok)" = False ] && echo 0 || echo 1)"
check "memory notes the failure once" "$([ "$(grep -c '^## Mail check FAILED' "$mem")" -eq 1 ] && echo 0 || echo 1)"
check "no raw Proton log in memory" "$(grep -q RESTY "$mem" && echo 1 || echo 0)"

echo "Same failure again:"
run outdated
check "consecutive_failures is 2" "$([ "$(field consecutive_failures)" = 2 ] && echo 0 || echo 1)"
check "memory still has one failure note" "$([ "$(grep -c '^## Mail check FAILED' "$mem")" -eq 1 ] && echo 0 || echo 1)"

echo "Proton works again, nothing unread:"
run empty
check "exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check "status file says ok, failures reset" "$([ "$(field ok)" = True ] && [ "$(field consecutive_failures)" = 0 ] && echo 0 || echo 1)"
check "memory notes the recovery after 2 failures" "$(grep -q 'after 2 failed sweeps' "$mem" && echo 0 || echo 1)"
check "no empty-inbox block in memory" "$(grep -q '^## Mail check — ' "$mem" && echo 1 || echo 0)"

echo "The sandbox proxy refuses the connection:"
run proxydeny
check "blames the proxy, not Proton" "$(echo "$out" | grep -q 'FAILED the sandbox proxy refused' && echo 0 || echo 1)"
rm -f "$tmp/state/proton-backoff.json" # the bare Forbidden also trips the 2 h backoff

echo "Unread mail:"
run unread
check "exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check "memory gets the inbox block" "$(grep -q '^## Mail check — ' "$mem" && echo 0 || echo 1)"
check "stdout carries the listing for email-check" "$(echo "$out" | grep -q '^Inbox (1 unread' && echo 0 || echo 1)"
check "each outage's recovery noted once (2 outages)" "$([ "$(grep -c '^## Mail check recovered' "$mem")" -eq 2 ] && echo 0 || echo 1)"

exit "$fail"
