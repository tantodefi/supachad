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
eval "$(sed -n -e '/^memory_plugin_patch() {/,/^}/p' -e '/^cmd_memory_register() {/,/^}/p' \
  -e '/^memory_runtime_install() {/,/^}/p' -e '/^memory_register_container() {/,/^}/p' \
  -e '/^MEMORY_[A-Z_]*=/p' "$here/chad-ops.sh")"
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
# Container mode: the bundle comes from the runtime cache, checked against its .sha256.
SANDBOX_MODE=container SANDBOX_CONTAINER=openshell-default--chad-x
RUNTIME_CACHE="$tmp/cache"
mkdir -p "$RUNTIME_CACHE"
docker() {
  echo "$*" >>"$tmp/docker.log"
  cat >/dev/null
}
INSTALLED="" KX=patched
kx() { case "$1" in *lancedb.linux-arm64-gnu.node*) echo "$INSTALLED" ;; *) echo "$KX" ;; esac }
sshp() { echo "$REG"; }
REG=registered
check "container: no bundle in the cache is reported" "$(cmd_memory_register)" bad
check "container: nothing copied without a bundle" "$([ -e "$tmp/docker.log" ] && echo copied || echo none)" none
echo bundle >"$RUNTIME_CACHE/memory-lancedb.tgz"
(cd "$RUNTIME_CACHE" && shasum -a 256 memory-lancedb.tgz >memory-lancedb.tgz.sha256)
check "container: installs the bundle and registers" "$(cmd_memory_register)" ok
check "container: bundle streamed into the sandbox" "$(grep -c 'tar xzf - --no-same-owner -C /usr/local/lib/chad-plugins' "$tmp/docker.log")" 1
echo tampered >"$RUNTIME_CACHE/memory-lancedb.tgz"
check "container: a bundle not matching its .sha256 is refused" "$(cmd_memory_register)" bad
INSTALLED=y REG=already
check "container: an installed, registered plugin is left alone" "$(cmd_memory_register)" ok
REG=failed
check "container: a failed registration is not success" "$(cmd_memory_register)" bad
KX="not patched: plugin changed"
check "container: a plugin the patch does not fit is left off" "$(cmd_memory_register)" bad
exit "$fail"
