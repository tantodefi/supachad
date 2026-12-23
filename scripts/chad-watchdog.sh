#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Uptime and failure alerts for Chad, from the Mac (launchd every 5 min:
# launchd/dev.nemoclaw.chad-watchdog.plist). Read-only: it repairs nothing,
# autorecover and the other watchdogs do that.
#
#   chad-watchdog.sh          run every check, log one line, alert on change
#   chad-watchdog.sh status   print the last state of each check
#
# Checks: the public site answers through Cloudflare (not 5xx), the pod is
# Running and ready, the shim and gateway answer inside the pod, the last email
# sweep reached Proton (chad-mail-check's status file) within EMAIL_MAX_H, and
# the memory and full backups are fresh. A check alerts (macOS notification) when it starts
# failing, again every CHAD_WATCHDOG_REMIND_H hours while it stays down, and
# once when it recovers. Log: ~/Library/Logs/chad-watchdog.log.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SITE="${CHAD_WATCHDOG_SITE:-https://chad.supachad.com/}"
KHOST="${CHAD_DOCKER_HOST:-openshell-cluster-nemoclaw}"
NS="${CHAD_K8S_NS:-openshell}"
POD="${CHAD_POD:-chad}"
STATE="${CHAD_WATCHDOG_STATE:-$HOME/.nemoclaw/state/watchdog}"
LOG="${CHAD_WATCHDOG_LOG:-$HOME/Library/Logs/chad-watchdog.log}"
REMIND_S=$((${CHAD_WATCHDOG_REMIND_H:-6} * 3600))
FULL_ROOT="${CHAD_FULL_BACKUP_ROOT:-$HOME/.nemoclaw/backups/full}"
FULL_MAX_H="${CHAD_WATCHDOG_FULL_MAX_H:-192}"
# email-check runs hourly except 03-05 UTC, so 4 h is the longest normal gap.
EMAIL_MAX_H="${CHAD_WATCHDOG_EMAIL_MAX_H:-5}"
EMAIL_STATUS="${CHAD_EMAIL_STATUS_FILE:-/sandbox/.openclaw/workspace/state/email-status.json}"
# Scripts it reads status from; the installed copy sets this to the live checkout.
SCRIPTS="${CHAD_WATCHDOG_SCRIPTS:-$HERE}"
NOTIFY="${CHAD_WATCHDOG_NOTIFY:-osascript}" # "none" in tests

umask 077
mkdir -p "$STATE" "$(dirname "$LOG")"

notify() {
  [ "$NOTIFY" = none ] && return 0
  osascript -e "display notification \"$2\" with title \"Chad watchdog\" subtitle \"$1\" sound name \"Basso\"" >/dev/null 2>&1 || true
}

# Each check prints a short reason on failure and returns non-zero.
check_site() {
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 20 "$SITE")
  case "$code" in
    2?? | 3?? | 401 | 403) return 0 ;;
    *)
      echo "site answered $code"
      return 1
      ;;
  esac
}
check_pod() {
  local s
  s=$(docker exec "$KHOST" kubectl get pod -n "$NS" "$POD" -o jsonpath='{.status.phase} {.status.containerStatuses[0].ready}' 2>/dev/null)
  [ "$s" = "Running true" ] || {
    echo "pod is '${s:-unreachable}'"
    return 1
  }
}
in_pod_http() { ssh -o BatchMode=yes -o ConnectTimeout=15 openshell-chad "curl -s -o /dev/null -w '%{http_code}' -m 10 $1" 2>/dev/null; }
check_shim() {
  local c
  c=$(in_pod_http http://127.0.0.1:8901/healthz)
  [ "$c" = 200 ] || {
    echo "shim /healthz ${c:-no answer}"
    return 1
  }
}
check_gateway() {
  local c
  c=$(in_pod_http http://127.0.0.1:18789/)
  [ "$c" = 200 ] || {
    echo "gateway ${c:-no answer}"
    return 1
  }
}
# The cron run shows "ok" even when the sweep failed (OpenClaw grades the
# agent turn, not the script), so read the sweep's own status file.
check_email() {
  local j
  j=$(docker exec "$KHOST" kubectl exec -n "$NS" "$POD" -- cat "$EMAIL_STATUS" 2>/dev/null)
  [ -n "$j" ] || {
    echo "no email sweep recorded"
    return 1
  }
  printf '%s' "$j" | python3 -c '
import json, sys, datetime as dt
s = json.load(sys.stdin)
age = (dt.datetime.now(dt.timezone.utc) - dt.datetime.fromisoformat(s["ts"].replace("Z", "+00:00"))).total_seconds() / 3600
if not s.get("ok"):
    print("email down: %s (%s sweeps)" % (s.get("reason", "?")[:90], s.get("consecutive_failures", "?")))
    sys.exit(1)
if age > float(sys.argv[1]):
    print("no email sweep for %d h" % age)
    sys.exit(1)
' "$EMAIL_MAX_H"
}
check_memory_backup() {
  bash "$SCRIPTS/chad-memory-backup.sh" status >/dev/null 2>&1 || {
    echo "memory backup overdue"
    return 1
  }
}
check_full_backup() {
  local d age
  d=$(find "$FULL_ROOT" -mindepth 1 -maxdepth 1 -type d -name '20*Z' 2>/dev/null | sort | tail -1)
  [ -n "$d" ] || {
    echo "no full backup"
    return 1
  }
  age=$((($(date +%s) - $(stat -f %m "$d")) / 3600))
  [ "$age" -le "$FULL_MAX_H" ] || {
    echo "full backup ${age} h old"
    return 1
  }
}

CHECKS="site pod shim gateway email memory_backup full_backup"

run() {
  local c reason now prev since last line="" downs=0
  now=$(date +%s)
  for c in $CHECKS; do
    if reason=$("check_$c" 2>/dev/null); then
      prev=$(cut -d' ' -f1 "$STATE/$c" 2>/dev/null)
      [ "$prev" = down ] && notify "$c recovered" "$c is OK again"
      echo "up $now $now" >"$STATE/$c"
      line="$line $c=ok"
    else
      downs=$((downs + 1))
      prev="" since="" last=""
      [ -f "$STATE/$c" ] && read -r prev since last <"$STATE/$c"
      if [ "$prev" != down ]; then
        notify "$c failing" "$reason"
        echo "down $now $now" >"$STATE/$c"
      elif [ $((now - ${last:-0})) -ge "$REMIND_S" ]; then
        notify "$c still failing" "$reason (since $(date -r "${since:-$now}" '+%a %H:%M'))"
        echo "down $since $now" >"$STATE/$c"
      fi
      line="$line $c=FAIL(${reason// /_})"
    fi
  done
  echo "$(date -u +%FT%TZ)$line" >>"$LOG"
  [ "$downs" = 0 ]
}

status() {
  local c s
  for c in $CHECKS; do
    s=$(cat "$STATE/$c" 2>/dev/null) || s="never run"
    echo "$c: $s"
  done
  tail -1 "$LOG" 2>/dev/null
}

case "${1:-run}" in
  run) run ;;
  status) status ;;
  *)
    sed -n '5,10p' "$0"
    exit 2
    ;;
esac
