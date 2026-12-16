#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-ops runtime-bins against an empty container (stubbed): cached bun,
# gbrain-bin and gbrain-lib.tgz go in only when they match runtime.lock.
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

# shellcheck source=gbrain-patches/runtime.lock
. "$here/gbrain-patches/runtime.lock"
check "runtime.lock pins a 40-char commit" "$(printf '%s' "$GBRAIN_COMMIT" | grep -cE '^[0-9a-f]{40}$')" 1
check "runtime.lock tag matches its version" "$GBRAIN_TAG" "v$GBRAIN_VERSION"

eval "$(sed -n -e '/^cached_ok() {/,/^}/p' -e '/^cmd_runtime_bins() {/,/^}/p' "$here/chad-ops.sh")"
GBRAIN_RUNTIME_VERSION="$GBRAIN_VERSION"
step() { :; }
ok() { echo "ok: $*"; }
bad() { echo "bad: $*"; }
kx() { echo "$1" >>"$tmp/kx.log"; } # empty container: every probe prints nothing
put_into_sandbox() { echo "$2" >>"$tmp/put.log"; }
SANDBOX_MODE=container
RUNTIME_CACHE="$tmp/cache"

fresh_cache() {
  rm -rf "$RUNTIME_CACHE" "$tmp"/*.log
  mkdir -p "$RUNTIME_CACHE"
  for b in gh proton-tool-bin bun gbrain-bin; do
    printf '%s\n' "$b" >"$RUNTIME_CACHE/$b"
    chmod 755 "$RUNTIME_CACHE/$b"
  done
  printf 'lib\n' >"$RUNTIME_CACHE/gbrain-lib.tgz"
  (cd "$RUNTIME_CACHE" && shasum -a 256 gbrain-lib.tgz >gbrain-lib.tgz.sha256)
  BUN_SHA256_aarch64=$(shasum -a 256 "$RUNTIME_CACHE/bun" | awk '{print $1}')
  GBRAIN_BUN_SHA256_aarch64=$(shasum -a 256 "$RUNTIME_CACHE/gbrain-bin" | awk '{print $1}')
}
puts() { sort "$tmp/put.log" 2>/dev/null | tr '\n' ' '; }

fresh_cache
out=$(cmd_runtime_bins)
check "pinned files all go in" "$(puts)" "/tmp/gbrain-bin /tmp/gbrain-lib.tgz /usr/local/bin/bun /usr/local/bin/gh /usr/local/bin/proton-tool-bin "
check "no complaints" "$(printf '%s\n' "$out" | grep -c '^bad')" 0
check "library extracted root-owned" "$(grep -c 'tar xzf /tmp/gbrain-lib.tgz --no-same-owner' "$tmp/kx.log")" 1
check "copied binaries made root-owned" "$(grep -c 'chown 0:0 /usr/local/bin/' "$tmp/kx.log")" 3

fresh_cache
printf 'other bun\n' >"$RUNTIME_CACHE/bun"
out=$(cmd_runtime_bins)
check "unpinned bun stays out" "$(puts | grep -c /usr/local/bin/bun)" 0
check "unpinned bun is reported" "$(printf '%s\n' "$out" | grep -c '^bad: bun .*runtime.lock')" 1

fresh_cache
printf 'other bun\n' >"$RUNTIME_CACHE/gbrain-bin"
out=$(cmd_runtime_bins)
check "unpinned gbrain-bin stays out" "$(puts | grep -c /tmp/gbrain-bin)" 0
check "unpinned gbrain-bin is reported" "$(printf '%s\n' "$out" | grep -c '^bad: gbrain-bin .*runtime.lock')" 1

fresh_cache
printf 'corrupt\n' >"$RUNTIME_CACHE/gbrain-lib.tgz"
out=$(cmd_runtime_bins)
check "corrupt library stays out" "$(puts | grep -c gbrain-lib)" 0
check "corrupt library is reported" "$(printf '%s\n' "$out" | grep -c '^bad: gbrain-lib.tgz')" 1
exit "$fail"
