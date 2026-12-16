#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-ops container-mode sshp: runs through docker exec into the gateway's
# namespace, passes the command intact, keeps its exit status, and falls back
# to `openshell sandbox exec` only when no gateway is running (exit 97).
# shellcheck disable=SC2016,SC2034,SC2317,SC2329 # sed patterns; used by the code under test
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else
  echo "  FAIL $1: got '$2', want '$3'"
  fail=1
fi; }

eval "$(sed -n '/^SANDBOX_USER_RUNNER=/,/"\$P"'"'"'$/p' "$here/chad-ops.sh")"
eval "$(sed -n -e '/^sandbox_user_exec() {/,/^}/p' -e '/^sshp() {/,/^}/p' "$here/chad-ops.sh")"
SANDBOX_MODE=container
SANDBOX_NAME=chad-next
GW_NAME=nemoclaw-8088
SANDBOX_CONTAINER=openshell-default--chad-next-x

# Stub docker: records its arguments, runs CHAD_CMD locally unless told the
# gateway is down (exit 97).
docker() {
  printf '%s\n' "$*" >"$tmp/docker-args"
  local cmd=""
  while [ $# -gt 0 ]; do
    case "$1" in -e)
      case "$2" in CHAD_CMD=*) cmd="${2#CHAD_CMD=}" ;; esac
      shift 2
      ;;
    *) shift ;; esac
  done
  [ -f "$tmp/gateway-down" ] && return 97
  sh -c "$cmd"
}
OPENSHELL_BIN="$tmp/openshell"
cat >"$OPENSHELL_BIN" <<EOF
#!/bin/sh
echo "fallback: \$*" >"$tmp/openshell-args"
while [ "\$1" != -- ]; do shift; done
shift
exec "\$@"
EOF
chmod 755 "$OPENSHELL_BIN"

check "runs the command" "$(sshp 'echo hello')" hello
check "keeps quotes and dollars" "$(sshp "printf '%s' 'a \"b\" \$HOME'")" 'a "b" $HOME'
check "goes through docker exec as root" "$(grep -c -- '-u 0' "$tmp/docker-args")" 1
check "does not use openshell exec" "$([ -e "$tmp/openshell-args" ] && echo used || echo unused)" unused
sandbox_user_exec 'exit 3' >/dev/null 2>&1
check "keeps the exit status" "$?" 3

touch "$tmp/gateway-down"
check "falls back when no gateway runs" "$(sshp 'echo via-fallback')" via-fallback
check "fallback used openshell exec" "$(grep -c 'sandbox exec -n chad-next' "$tmp/openshell-args")" 1

[ "$fail" -eq 0 ] && echo "PASS chad-ops container exec" || echo "FAIL chad-ops container exec"
exit "$fail"
