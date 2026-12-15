#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-ops memory-register, with the pod replaced by stubs: a failed patch or
# registration must not say "ok". chad-memory/patch-plugin.test.mts tests the patch itself.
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

# Load only the code under test; chad-ops.sh itself dispatches on "$1".
eval "$(sed -n -e '/^memory_plugin_patch() {/,/^}/p' -e '/^cmd_memory_register() {/,/^}/p' "$here/chad-ops.sh")"
HERE="$here"
step() { :; }
ok() { echo "ok"; }
warn() { echo "warn"; }
bad() { echo "bad"; }

# The patch reaches the sandbox intact and runs there.
kx() { sh -c "$1"; }
export MEMORY_PLUGIN_FILE="$tmp/index.js"
cp "$here/chad-memory/memory-lancedb-index.js.txt" "$MEMORY_PLUGIN_FILE"
check "patch runs in the sandbox" "$(memory_plugin_patch)" patched

SANDBOX_MODE=pod
kx() { echo "$KX"; }
sshp() { case "$1" in *"python3 -c"*) echo "$CUR" ;; *) echo "$REG" ;; esac }
KX=patched CUR="None None False None" REG=registered
check "registers" "$(cmd_memory_register)" ok
REG="Traceback KeyError"
check "a crash is not reported as success" "$(cmd_memory_register)" bad
CUR="True memory-lancedb True nvidia/nemotron-3-embed-1b" REG=registered
check "the retired model is replaced" "$(cmd_memory_register)" ok
KX=""
check "left off when the patch fails" "$(cmd_memory_register)" bad
SANDBOX_MODE=container
check "container mode is skipped" "$(cmd_memory_register)" warn
exit "$fail"
