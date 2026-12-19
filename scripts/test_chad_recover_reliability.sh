#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Recover must not report success over a failed brain restore, and autorecover
# must not hang for good (2026-12-16: a silent import failure, then a 16 h
# `gbrain stats` stall that held the autorecover lock). The pod is replaced by stubs.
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
eval "$(sed -n -e '/^cmd_restore_data() {/,/^}/p' -e '/^mark_recovered() {/,/^}/p' \
  -e '/^sshp() {/,/^}/p' -e '/^sshin() {/,/^}/p' "$here/chad-ops.sh")"
step() { :; }
ok() { echo "ok:$*"; }
warn() { echo "warn:$*"; }
bad() { echo "bad:$*"; }

# ── restore-data reports the restore script's real exit code ──
real_sshp="$(declare -f sshp)"
sshp() {
  case "$1" in
    *"gbrain stats"*) echo 0 ;;
    *IDENTITY.md*) : ;;
    *chad-restore-from-github*) printf '[restore] Brain import failed (exit 1)\nrestore-rc=%s\n' "$RC" ;;
  esac
}
pushed="$tmp/pushed"
cmd_deploy() { echo "$*" >>"$pushed"; }
RC=1
out="$(cmd_restore_data)"
check "the current restore script replaces the image's first" "$(grep -c 'chad-restore-from-github.sh' "$pushed")" 1
check "a failed restore is reported as failed" "$(printf '%s\n' "$out" | grep -c '^bad:restore-data failed (exit 1)')" 1
check "and not as done" "$(printf '%s\n' "$out" | grep -c '^ok:')" 0
RC=0
check "a clean restore is reported as done" "$(cmd_restore_data | grep -c '^ok:restore-data done')" 1

# ── the marker probes are bounded inside the sandbox ──
seen="$tmp/seen"
: >"$seen"
sshp() {
  echo "$1" >>"$seen"
  case "$1" in *"cron list"*) echo '{"jobs":[1,2,3,4,5,6,7,8,9]}' ;; *"gbrain stats"*) echo "Pages: 5" ;; esac
}
POD_CRONS=9 RECOVERED_MARK=/tmp/m
mark_recovered >/dev/null
check "gbrain stats runs under timeout" "$(grep -c '^timeout [0-9]* gbrain stats' "$seen")" 1
check "cron list runs under timeout" "$(grep -c '^timeout [0-9]* openclaw cron list' "$seen")" 1

# ── ssh notices a dead link instead of waiting forever ──
eval "$real_sshp"
SANDBOX_MODE=pod SSH_HOST=h
ssh() { printf '%s\n' "$@" >"$tmp/ssh-args"; }
sshp 'true'
check "sshp sets ServerAliveInterval" "$(grep -c '^ServerAliveInterval=' "$tmp/ssh-args")" 1
sshin 'true' </dev/null
check "sshin sets ServerAliveInterval" "$(grep -c '^ServerAliveInterval=' "$tmp/ssh-args")" 1

# ── the autorecover watchdog ends a hung recover ──
# Run cmd_autorecover in its own process group with a recover that hangs.
cat >"$tmp/run.sh" <<EOF
#!/usr/bin/env bash
$(sed -n '/^cmd_autorecover() {/,/^}/p' "$here/chad-ops.sh")
step() { :; }; ok() { :; }; warn() { :; }
SANDBOX_MODE=container RECOVERED_MARK=/m
sshp() { echo missing; }
cmd_recover() { sleep 30; echo finished; }
HOME="$tmp/home" TMPDIR="$tmp/" CHAD_AUTORECOVER_MAX_SECS=1 cmd_autorecover
EOF
chmod +x "$tmp/run.sh"
start=$(date +%s)
rc=$(
  perl -e 'setpgrp(0,0); exec @ARGV' "$tmp/run.sh" >"$tmp/run.out" 2>&1
  echo $?
)
elapsed=$(($(date +%s) - start))
check "a hung recover is stopped" "$([ "$elapsed" -lt 15 ] && echo yes || echo "no (${elapsed}s)")" yes
check "and does not finish" "$(grep -c finished "$tmp/run.out")" 0
check "its lock is released" "$([ -d "$tmp/chad-autorecover.lock" ] && echo held || echo free)" free
check "exit is by signal" "$rc" 143

# ── the cold copy is tried right after the chad-state import ──
check "brain-restore follows restore-data" "$(sed -n '/^cmd_recover() {/,/^}/p' "$here/chad-ops.sh" | grep -A1 '^  cmd_restore_data' | grep -c cmd_brain_restore)" 1

# ── chad-restore-from-github keeps gbrain's errors and fails ──
r="$here/chad-restore-from-github.sh"
# shellcheck disable=SC2016 # literal text searched for
check "import stderr is not discarded" "$(grep -c 'gbrain import "\$tmp_dir/state/brain" --no-embed 2>/dev/null' "$r")" 0
check "an import failure marks the restore failed" "$(grep -c 'restore_failed=1' "$r")" 1
check "and the restore exits non-zero" "$(grep -A2 'Restore finished with failures' "$r" | grep -c 'exit 1')" 1
bash -n "$r" && check "restore script parses" ok ok

exit "$fail"
