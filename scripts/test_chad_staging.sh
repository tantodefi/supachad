#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-staging.sh guards, with launchctl, docker, lsof and openshell stubbed:
# it must refuse live targets, never copy the live gateway into the throwaway
# HOME, and put the Homebrew service label back exactly as it found it.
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

# A fake home with live (8080) and staging (8088) gateways enrolled.
export HOME="$tmp/home"
mkdir -p "$HOME/.config/openshell/gateways/nemoclaw" "$HOME/.config/openshell/gateways/nemoclaw-8088" \
  "$HOME/.config/openshell/gateways/other-live" "$HOME/.nemoclaw" "$HOME/.local/bin" "$HOME/.docker/run"
echo '{"endpoint":"https://127.0.0.1:8080"}' >"$HOME/.config/openshell/gateways/nemoclaw/metadata.json"
echo '{"endpoint":"https://127.0.0.1:8080"}' >"$HOME/.config/openshell/gateways/other-live/metadata.json"
echo '{"endpoint":"https://127.0.0.1:8088"}' >"$HOME/.config/openshell/gateways/nemoclaw-8088/metadata.json"
printf nemoclaw >"$HOME/.config/openshell/active_gateway"
echo '{}' >"$HOME/.nemoclaw/sandboxes.json"
echo bin >"$HOME/.local/bin/openshell"

# Stub launchctl keeps one label's state in a file.
mkdir -p "$tmp/bin"
echo enabled >"$tmp/label"
cat >"$tmp/bin/launchctl" <<EOF
#!/bin/sh
case "\$1" in
  print-disabled) printf '\t\t"sh.brew.openshell" => %s\n' "\$(cat "$tmp/label")" ;;
  disable) echo disabled >"$tmp/label" ;;
  enable) echo enabled >"$tmp/label" ;;
esac
EOF
printf '#!/bin/sh\nexit 0\n' >"$tmp/bin/docker"
printf '#!/bin/sh\necho "COMMAND PID"\necho "com.docke 7566"\n' >"$tmp/bin/lsof"
printf '#!/bin/sh\necho "$@" >>"%s/openshell-calls"\n' "$tmp" >"$tmp/bin/openshell"
chmod 755 "$tmp/bin"/*
export CHAD_STAGING_LAUNCHCTL="$tmp/bin/launchctl" CHAD_STAGING_DOCKER="$tmp/bin/docker" \
  CHAD_STAGING_LSOF="$tmp/bin/lsof" CHAD_STAGING_OPENSHELL="$tmp/bin/openshell" \
  CHAD_STAGING_STATE="$tmp/state" CHAD_STAGING_SOURCE_ONLY=1

# shellcheck source=chad-staging.sh
. "$here/chad-staging.sh"
set +e

# Live targets are refused.
check "refuses the live port" "$(PORT=8080 refuse_live 2>&1 >/dev/null | grep -c refusing)" 1
check "refuses sandbox chad" "$(NAME=chad refuse_live 2>&1 >/dev/null | grep -c refusing)" 1
check "refuses gateway nemoclaw" "$(GATEWAY=nemoclaw refuse_live 2>&1 >/dev/null | grep -c refusing)" 1
check "accepts staging" "$(
  refuse_live 2>&1
  echo $?
)" 0

# The throwaway HOME cannot reach live Chad.
th="$tmp/th"
make_home "$th"
check "live gateway removed" "$([ -e "$th/.config/openshell/gateways/nemoclaw" ] && echo present || echo gone)" gone
check "other live-port gateway removed" "$([ -e "$th/.config/openshell/gateways/other-live" ] && echo present || echo gone)" gone
check "staging gateway kept" "$([ -e "$th/.config/openshell/gateways/nemoclaw-8088" ] && echo present || echo gone)" present
check "staging gateway active" "$(cat "$th/.config/openshell/active_gateway")" nemoclaw-8088
check "real config untouched" "$(cat "$HOME/.config/openshell/active_gateway")" nemoclaw
check "docker run dir linked" "$([ -L "$th/.docker/run" ] && echo linked)" linked

# label_state reads launchctl's output.
check "label enabled" "$(label_state sh.brew.openshell)" enabled
echo disabled >"$tmp/label"
check "label disabled" "$(label_state sh.brew.openshell)" disabled
echo enabled >"$tmp/label"

# down restores the label to its state at up, and reports a changed live file.
mkdir -p "$tmp/state"
REAL_HOME="$HOME"
printf chad-next >"$tmp/state/name"
live_snapshot >"$tmp/state/live-before"
echo enabled >"$tmp/state/brew-label-before"
"$CHAD_STAGING_LAUNCHCTL" disable "gui/0/sh.brew.openshell"
mkdir -p "$HOME/.nemoclaw-test-home-x"
printf '%s' "$HOME/.nemoclaw-test-home-x" >"$tmp/state/home"
out="$(cmd_down 2>&1)"
rc=$?
check "down re-enables the label" "$(cat "$tmp/label")" enabled
check "down reports live unchanged" "$(printf '%s' "$out" | grep -c 'live unchanged')" 1
check "down exits 0 when live unchanged" "$rc" 0
check "down removes the throwaway home" "$([ -e "$HOME/.nemoclaw-test-home-x" ] && echo present || echo gone)" gone

printf chad-next >"$tmp/state/name"
live_snapshot >"$tmp/state/live-before"
echo disabled >"$tmp/state/brew-label-before"
printf '%s' "$HOME/.nemoclaw-test-home-y" >"$tmp/state/home"
echo changed >"$HOME/.nemoclaw/sandboxes.json"
out="$(cmd_down 2>&1)"
rc=$?
check "down leaves a label that was disabled disabled" "$(cat "$tmp/label")" disabled
check "down reports a changed live file" "$(printf '%s' "$out" | grep -c 'LIVE CHANGED')" 1
check "down exits 1 when live changed" "$rc" 1

# Recover installs gbrain/bun first, from the real home's cache (the throwaway HOME has none).
steps=$(grep -oE 'for c in [a-z -]+; do' "$here/chad-staging.sh" | head -1)
check "recover starts with runtime-bins" "$(printf '%s' "$steps" | awk '{print $4}')" runtime-bins
# shellcheck disable=SC2016 # a literal pattern
check "recover reads the real runtime cache" "$(grep -c 'CHAD_RUNTIME_CACHE="${CHAD_RUNTIME_CACHE:-$REAL_HOME/' "$here/chad-staging.sh")" 1

[ "$fail" -eq 0 ] && echo "PASS chad-staging guards" || echo "FAIL chad-staging guards"
exit "$fail"
