#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-staging.sh — build, test and remove a throwaway Chad sandbox on the
# OpenShell 0.0.116 staging gateway (nemoclaw-8088) without touching live Chad.
#
#   chad-staging.sh up      [--name chad-next] [--model <id>]   onboard + deploy + safe recover
#   chad-staging.sh agent   [--model <id>] <message>            one agent turn, prints JSON summary
#   chad-staging.sh down                                         delete sandbox, undo guards, compare live
#   chad-staging.sh status
#
# Guards (docs/design/CHAD-UPGRADE-PLAN-2026-12.md, "Rehearsal results"):
# - The Homebrew OpenShell service (launchd label sh.brew.openshell) is disabled
#   while staging is up: onboard can start it, and it binds 127.0.0.1:8080 in
#   front of live Chad's cluster. Its previous state is restored by `down`.
# - A watcher logs any listener on 8080 other than the one present at `up`.
# - NemoClaw runs with a throwaway HOME whose OpenShell config has no gateway on
#   the live port, with the staging gateway active.
# - Only cron-free, credential-free recover steps run. A second Chad with Chad's
#   jobs and logins would send mail and notify people twice.
# - Live settings, registry, CLI binary and container list are snapshotted at
#   `up` and compared at `down`.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
GATEWAY="${CHAD_STAGING_GATEWAY:-nemoclaw-8088}"
PORT="${CHAD_STAGING_PORT:-8088}"
LIVE_PORT="${CHAD_LIVE_PORT:-8080}"
NAME="chad-next"
MODEL="${CHAD_STAGING_MODEL:-nvidia/nemotron-3.5-super-vl-120b-a12b}"
CONTROL_PORT="${CHAD_STAGING_CONTROL_PORT:-18792}"
STATE="${CHAD_STAGING_STATE:-$HOME/.nemoclaw/staging}"
OPENSHELL="${CHAD_STAGING_OPENSHELL:-/opt/homebrew/opt/openshell/bin/openshell}"
NEMOCLAW="${CHAD_STAGING_NEMOCLAW:-nemoclaw}"
DOCKER="${CHAD_STAGING_DOCKER:-docker}"
LAUNCHCTL="${CHAD_STAGING_LAUNCHCTL:-launchctl}"
LSOF="${CHAD_STAGING_LSOF:-lsof}"
BREW_LABEL="sh.brew.openshell"
LIVE_CREDS="${CHAD_HOST_CREDS:-$HOME/.nemoclaw/credentials.json}"
REAL_HOME="$HOME"

say() { printf '==> %s\n' "$*"; }
die() {
  printf 'chad-staging: %s\n' "$*" >&2
  exit 1
}

refuse_live() {
  [ "$PORT" != "$LIVE_PORT" ] || die "staging port $PORT is the live port; refusing"
  [ "$NAME" != chad ] || die "sandbox name 'chad' is live Chad; refusing"
  case "$GATEWAY" in nemoclaw) die "gateway 'nemoclaw' is live Chad's; refusing" ;; esac
}

gui() { printf 'gui/%s' "$(id -u)"; }

# "enabled", "disabled" or "unset" for a launchd label.
label_state() {
  local line
  line="$("$LAUNCHCTL" print-disabled "$(gui)" 2>/dev/null | grep -F "\"$1\"" || true)"
  case "$line" in
    *'=> disabled'* | *'=> true'*) echo disabled ;;
    *'=> enabled'* | *'=> false'*) echo enabled ;;
    *) echo unset ;;
  esac
}

live_snapshot() {
  {
    find "$REAL_HOME/.config/openshell" -type f -exec shasum -a 256 {} + 2>/dev/null | sort -k2
    shasum -a 256 "$REAL_HOME/.nemoclaw/sandboxes.json" "$REAL_HOME/.local/bin/openshell" 2>/dev/null || true
    "$DOCKER" ps --format '{{.Names}}' 2>/dev/null | grep -v "^openshell-default--${NAME}-" | sort || true
  }
}

port_listeners() {
  "$LSOF" -nP -iTCP:"$LIVE_PORT" -sTCP:LISTEN 2>/dev/null | awk 'NR>1{print $1" "$2}' | sort -u
}

# Copy the user's OpenShell config without any gateway on the live port and
# with the staging gateway active.
make_home() {
  local th="$1" g
  mkdir -p "$th/.config" "$th/.docker"
  chmod 700 "$th"
  cp -Rp "$REAL_HOME/.config/openshell" "$th/.config/"
  for g in "$th/.config/openshell/gateways"/*; do
    [ -d "$g" ] || continue
    if [ "$(basename "$g")" = nemoclaw ] || grep -rqs "127.0.0.1:${LIVE_PORT}\b" "$g"; then rm -rf "$g"; fi
  done
  [ -d "$th/.config/openshell/gateways/$GATEWAY" ] || die "staging gateway '$GATEWAY' is not enrolled in ~/.config/openshell"
  printf '%s' "$GATEWAY" >"$th/.config/openshell/active_gateway"
  for d in cli-plugins run contexts buildx; do
    [ -e "$REAL_HOME/.docker/$d" ] && ln -s "$REAL_HOME/.docker/$d" "$th/.docker/$d"
  done
  [ -f "$REAL_HOME/.docker/config.json" ] && cp "$REAL_HOME/.docker/config.json" "$th/.docker/"
  return 0
}

staging_env() {
  HOME="$(cat "$STATE/home")" PATH="$(dirname "$OPENSHELL"):/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin" "$@"
}

os() { staging_env "$OPENSHELL" -g "$GATEWAY" "$@"; }

container() { "$DOCKER" ps --format '{{.Names}}' | grep -E "^openshell-default--${NAME}-" | head -1; }

cmd_up() {
  refuse_live
  [ ! -f "$STATE/home" ] || die "staging is already up (run: $0 down)"
  mkdir -p "$STATE"
  chmod 700 "$STATE"
  printf '%s' "$NAME" >"$STATE/name"

  say "snapshot live"
  live_snapshot >"$STATE/live-before"
  port_listeners >"$STATE/port-before"

  say "guard: disable $BREW_LABEL (was $(label_state "$BREW_LABEL"))"
  label_state "$BREW_LABEL" >"$STATE/brew-label-before"
  "$LAUNCHCTL" disable "$(gui)/$BREW_LABEL"

  say "guard: watch port $LIVE_PORT"
  touch "$STATE/watch-on"
  (
    while [ -f "$STATE/watch-on" ]; do
      now="$(port_listeners)"
      [ "$now" = "$(cat "$STATE/port-before")" ] || echo "$(date -u +%FT%TZ) unexpected $LIVE_PORT listeners: $now" >>"$STATE/port-alerts"
      sleep 10
    done
  ) &
  echo $! >"$STATE/watch-pid"

  local th
  th="$(mktemp -d "$REAL_HOME/.nemoclaw-test-home-XXXXXX")"
  make_home "$th"
  printf '%s' "$th" >"$STATE/home"

  say "clear the old '$NAME' and providers NemoClaw holds no receipt for on $GATEWAY"
  os sandbox delete "$NAME" >/dev/null 2>&1 || true
  os provider delete nemoclaw-nvidia-prod-v1 >/dev/null 2>&1 || true

  say "onboard $NAME on $GATEWAY ($MODEL)"
  [ -r "$LIVE_CREDS" ] || die "no credentials file at $LIVE_CREDS"
  NVIDIA_API_KEY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("NVIDIA_API_KEY",""))' "$LIVE_CREDS")" \
  NEMOCLAW_GATEWAY_PORT="$PORT" NEMOCLAW_DASHBOARD_PORT="$CONTROL_PORT" NEMOCLAW_OPENSHELL_BIN="$OPENSHELL" \
  NEMOCLAW_YES=1 NEMOCLAW_PROVIDER=build NEMOCLAW_MODEL="$MODEL" NEMOCLAW_IGNORE_RUNTIME_RESOURCES=1 \
    staging_env "$NEMOCLAW" onboard --non-interactive --yes-i-accept-third-party-software --fresh \
    --recreate-sandbox --name "$NAME" --control-ui-port "$CONTROL_PORT" --from "$HERE/../Dockerfile" \
    >"$STATE/onboard.log" 2>&1 || die "onboard failed: see $STATE/onboard.log"

  say "deploy Chad's layer"
  CHAD_DEPLOY_VIA=container CHAD_SANDBOX="$NAME" bash "$HERE/chad-deploy.sh" --push >"$STATE/deploy.log" 2>&1 \
    || die "deploy failed: see $STATE/deploy.log"

  say "recover (no crons, no credentials)"
  local c
  # runtime-bins first: the image has no gbrain or bun, and gbrain-fix needs them.
  # Its cache lives in the real home; the throwaway HOME has none.
  for c in runtime-bins chown gbrain-fix skills-register mcp-register memory-register bonjour-off; do
    staging_env env CHAD_SANDBOX_MODE=container CHAD_SANDBOX="$NAME" CHAD_GATEWAY="$GATEWAY" \
      CHAD_RUNTIME_CACHE="${CHAD_RUNTIME_CACHE:-$REAL_HOME/.nemoclaw/cache/runtime-bins}" \
      CHAD_OPENSHELL_BIN="$OPENSHELL" bash "$HERE/chad-ops.sh" "$c" >>"$STATE/recover.log" 2>&1 || true
  done
  grep -E '✓|✗|!' "$STATE/recover.log" | sed 's/\x1b\[[0-9;]*m//g' || true
  say "up: $NAME on $GATEWAY. Next: $0 agent 'hello'  then  $0 down"
}

# One agent turn. `openshell sandbox exec` does not return for long agent runs
# on 0.0.116, so run in the gateway's network namespace as the sandbox user.
cmd_agent() {
  local model="" c gw_pid
  if [ "${1:-}" = --model ]; then
    model="$2"
    shift 2
  fi
  [ $# -ge 1 ] || die "usage: $0 agent [--model <id>] <message>"
  c="$(container)"
  [ -n "$c" ] || die "no running $NAME container"
  gw_pid="$("$DOCKER" exec "$c" pgrep -o -f "^openclaw-gateway" || true)"
  [ -n "$gw_pid" ] || die "no openclaw-gateway process in $c"
  # shellcheck disable=SC2016 # expanded by the shell inside the container
  "$DOCKER" exec -u 0 -e MSG="$1" -e MODEL="$model" -e GWPID="$gw_pid" "$c" sh -c '
    set -- --json --agent main --session-id "staging-$$" --message "$MSG" --timeout 280
    [ -n "$MODEL" ] && set -- "$@" --model "$MODEL"
    out=$(timeout -k 5 300 nsenter -t "$GWPID" -n -- setpriv --reuid="$(id -u sandbox)" --regid="$(id -g sandbox)" \
      --init-groups env HOME=/sandbox openclaw agent "$@" </dev/null 2>/tmp/staging-agent.err)
    printf "%s" "$out" | python3 -c "
import json, sys
raw = sys.stdin.read()
try:
    d = json.loads(raw[raw.index(\"{\"):])
except ValueError:
    print(\"no JSON from openclaw agent; stderr tail:\"); print(open(\"/tmp/staging-agent.err\").read()[-800:]); sys.exit(1)
r = d.get(\"result\", d)
m = (r.get(\"meta\") or {}).get(\"agentMeta\") or {}
print(json.dumps({\"status\": d.get(\"status\"), \"model\": m.get(\"model\"), \"text\": [p.get(\"text\") for p in r.get(\"payloads\", [])]}))
"'
}

cmd_down() {
  [ -f "$STATE/home" ] || die "staging is not up"
  NAME="$(cat "$STATE/name" 2>/dev/null || echo "$NAME")"
  refuse_live
  say "delete $NAME"
  os sandbox delete "$NAME" >/dev/null 2>&1 || true

  local before
  before="$(cat "$STATE/brew-label-before" 2>/dev/null || echo enabled)"
  say "restore $BREW_LABEL to $before"
  case "$before" in
    disabled) "$LAUNCHCTL" disable "$(gui)/$BREW_LABEL" ;;
    *) "$LAUNCHCTL" enable "$(gui)/$BREW_LABEL" ;;
  esac

  local th
  th="$(cat "$STATE/home")"
  rm -f "$STATE/home" "$STATE/watch-on"
  kill "$(cat "$STATE/watch-pid" 2>/dev/null)" 2>/dev/null || true
  case "$th" in "$REAL_HOME"/.nemoclaw-test-home-*)
    if [ -d "$th" ]; then
      chmod -R u+w "$th"
      rm -rf "$th"
    fi
    ;;
  esac

  say "compare live with the snapshot from up"
  local rc=0
  if ! live_snapshot | diff "$STATE/live-before" - >"$STATE/live-diff"; then
    echo "LIVE CHANGED:"
    cat "$STATE/live-diff"
    rc=1
  else
    echo "live unchanged"
  fi
  if [ -s "$STATE/port-alerts" ]; then
    echo "PORT $LIVE_PORT ALERTS:"
    cat "$STATE/port-alerts"
    rc=1
  fi
  rm -f "$STATE/watch-pid" "$STATE/name" "$STATE/port-alerts"
  return "$rc"
}

cmd_status() {
  if [ -f "$STATE/home" ]; then
    echo "up: $(cat "$STATE/name") on $GATEWAY; $BREW_LABEL=$(label_state "$BREW_LABEL")"
    [ -s "$STATE/port-alerts" ] && cat "$STATE/port-alerts"
  else
    echo "down"
  fi
  return 0
}

main() {
  local cmd="${1:-}"
  shift || true
  while [ $# -gt 0 ]; do
    case "$1" in
      --name)
        NAME="$2"
        shift 2
        ;;
      --model)
        [ "$cmd" = agent ] && break
        MODEL="$2"
        shift 2
        ;;
      *) break ;;
    esac
  done
  case "$cmd" in
    up) cmd_up ;;
    agent) cmd_agent "$@" ;;
    down) cmd_down ;;
    status) cmd_status ;;
    *) sed -n '4,10p' "$0" | sed 's/^# \{0,1\}//' && exit 2 ;;
  esac
}

[ "${CHAD_STAGING_SOURCE_ONLY:-0}" = 1 ] || main "$@"
