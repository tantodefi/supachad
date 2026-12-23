#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-ops.sh — one host-side dispatcher for the recurring Chad operations that
# otherwise turn into 10 ad-hoc ssh/kubectl/launchctl commands. Small atomic
# subcommands, plus a few *composed* "situation" commands (doctor / recover /
# gate-sync) that chain them in the right order. Every step is idempotent: it
# checks current state and skips work that's already healthy, so a partial run
# (e.g. an interrupted cold-start recovery) is finished by simply re-running.
#
# Runs on the HOST (needs docker+kubectl to the node, launchctl for the
# watchdogs, ssh to the sandbox). It is NOT deployed to the pod.
#
# ── Situations this codifies ────────────────────────────────────────────────
#   chad-ops doctor         Read-only: is anything broken right now?
#   chad-ops recover        Pod restarted / cold start — bring Chad fully back.
#   chad-ops gate-sync      Operators changed — push allowlist + senders + restart shim.
#   chad-ops senders-sync   Push email sender lists + per-sender auto-action rules (no restart).
#
# ── Atomic building blocks ──────────────────────────────────────────────────
#   chad-ops deploy [--all] chad-deploy push (binaries/config → pod)
#   chad-ops verify         chad-deploy verify (drift/absent report)
#   chad-ops chown          Fix /sandbox/.openclaw ownership (root → sandbox)
#   chad-ops gbrain-fix     Recreate the gbrain-bin stub the wrapper needs
#   chad-ops restart-shim   Bounce chad-shim + wait for :8901
#   chad-ops restart-gateway  Bounce openclaw gateway + wait for :18789
#   chad-ops creds-sync     Host creds → pod credentials.json (GITHUB_TOKEN, etc.)
#   chad-ops gh-auth        Write sandbox gh hosts.yml from GITHUB_TOKEN (github skills)
#   chad-ops proton-wrap    Reinstall the proton-tool creds wrapper (email-check, calendar)
#   chad-ops handshake-sync Re-sync the rotated SSH handshake secret after a cluster restart
#   chad-ops cli-mtls       Restore host CLI certs for the 0.0.20 gateway (after a cutover)
#   chad-ops gbrain-dims    Migrate a re-initialized brain to vector(2048) before embedding
#   chad-ops restore-data   chad-restore-from-github (workspace/memory/gbrain/cron)
#   chad-ops restore-runtime Restore missing [runtime] files (gate policy, budget, queue)
#   chad-ops cron-reload    Re-register crons from the restored jobs.json
#   chad-ops autorecover    (launchd) run recover only if the sandbox was wiped
#   chad-ops embed-backfill Backfill gbrain embeddings (bg) after a restore
#   chad-ops brain-restore  gbrain from the Mac's cold copy, if the brain is empty
#   chad-ops memory-restore LanceDB memories from the Mac backup, if the sandbox table is empty
#   chad-ops memory-audit   Read-only: startup files (size, stock templates), LanceDB rows, duplicate gbrain books, unused skills ("skills --apply" turns those off)
#   chad-ops chat-prune     Drop chat/<id> brain pages for chats deleted in OpenWebUI
#   chad-ops memory-register  Enable memory-lancedb (auto-recall/capture) in the memory slot
#   chad-ops bonjour-off    Disable the mDNS plugin that crashes the gateway
#   chad-ops gbrain-config  Rewrite gbrain embed config (NVIDIA key/model)
#   chad-ops skills-register  Set skills.load.extraDirs → Chad's custom skills
#   chad-ops skills-trim      Turn off unused bundled skills/plugins (CHAD_SKILLS_OFF)
#   chad-ops mcp-register   Register the chad-webui MCP server (webui__* tools)
#   chad-ops gate-check     Verify the Chad-lite allowlist denies/allows correctly
#   chad-ops inbox-prune    Strip watchdog error noise from the agent-inbox
#
# Usage: chad-ops.sh <command> [args];  chad-ops.sh --help
# Env overrides: CHAD_SSH_HOST, CHAD_DOCKER_HOST, CHAD_K8S_NS, CHAD_POD,
#                CHAD_SHIM_PORT, CHAD_GATEWAY_PORT, CHAD_HOST_CREDS, SMITHERS_DIR.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# launchd starts us with a short PATH. chad-deploy needs md5 (/sbin) and
# autorecover needs lsof (/usr/sbin); without them the 2026-11-27 recovery failed
# all 74 pushes. ~/.local/bin holds the 0.0.36 openshell the pod gateway needs.
export PATH="$HOME/.local/bin:$PATH:/usr/sbin:/sbin"
SSH_HOST="${CHAD_SSH_HOST:-openshell-chad}"
DOCKER_HOST="${CHAD_DOCKER_HOST:-openshell-cluster-nemoclaw}"
K8S_NS="${CHAD_K8S_NS:-openshell}"
POD="${CHAD_POD:-chad}"
SHIM_PORT="${CHAD_SHIM_PORT:-8901}"
GW_PORT="${CHAD_GATEWAY_PORT:-18789}"
HOST_CREDS="${CHAD_HOST_CREDS:-${HOME}/.nemoclaw/credentials.json}"
# gbrain's embedder (gbrain migrate embeddings --to sets it; doctor checks it).
GBRAIN_EMBED_MODEL=openrouter:openai/text-embedding-3-small
SHIM_KEY_FILE="/sandbox/.openclaw-data/state/shim-api-key"
ALLOWLIST_FILE="/sandbox/.openclaw-data/state/operator-allowlist"
SENDERS_FILE="/sandbox/.openclaw-data/state/email-senders.json"
AUTO_ACTIONS_FILE="/sandbox/.openclaw-data/auto-actions.json"
INBOX="/sandbox/.openclaw-data/state/agent-inbox.jsonl"
CRON_JOBS="/sandbox/.openclaw-data/cron/jobs.json"
GUI="gui/$(id -u)"
POD_CRONS=9 # crons in jobs.json that run in the pod; recovery is not complete below this

# Container-model (OpenShell 0.0.116 docker driver) support. CHAD_SANDBOX_MODE=
# container routes kx() (root ops) through `docker exec -u 0 <container>` and
# sshp() (sandbox-user ops) through gateway-mediated `openshell sandbox exec`,
# instead of the pod's kubectl/ssh path. See #42.
SANDBOX_MODE="${CHAD_SANDBOX_MODE:-pod}"
SANDBOX_NAME="${CHAD_SANDBOX:-$POD}"
GW_NAME="${CHAD_GATEWAY:-nemoclaw-8088}"
OPENSHELL_BIN="${CHAD_OPENSHELL_BIN:-/opt/homebrew/opt/openshell/bin/openshell}"
OPENSHELL_LEGACY_BIN="${CHAD_OPENSHELL_LEGACY_BIN:-$HOME/.local/bin/openshell}" # 0.0.36, pod gateway
SANDBOX_CONTAINER=""
if [ "$SANDBOX_MODE" = container ]; then
  SANDBOX_CONTAINER="$(docker ps --format '{{.Names}}' 2>/dev/null | grep -E "^openshell-default--${SANDBOX_NAME}-" | head -1)"
  # Thread the mode to sub-scripts (chad-deploy reads CHAD_DEPLOY_VIA/CHAD_SANDBOX).
  export CHAD_DEPLOY_VIA=container
  export CHAD_SANDBOX="$SANDBOX_NAME"
fi

# ── Output helpers ──────────────────────────────────────────────────────────
RED='\033[0;31m' GRN='\033[0;32m' YEL='\033[1;33m' BLU='\033[0;34m' DIM='\033[2m' RST='\033[0m'
step() { printf '%b==>%b %s\n' "$BLU" "$RST" "$*"; }
ok() { printf '  %b✓%b %s\n' "$GRN" "$RST" "$*"; }
warn() { printf '  %b!%b %s\n' "$YEL" "$RST" "$*"; }
bad() { printf '  %b✗%b %s\n' "$RED" "$RST" "$*"; }
dim() { printf '    %b%s%b\n' "$DIM" "$*" "$RST"; }

kx() {
  if [ "$SANDBOX_MODE" = container ]; then
    docker exec -u 0 "$SANDBOX_CONTAINER" sh -c "$1" </dev/null 2>&1 | grep -viE 'UNDICI|trace-warnings'
  else
    docker exec "$DOCKER_HOST" kubectl exec -n "$K8S_NS" "$POD" -- sh -c "$1" </dev/null 2>&1 | grep -viE 'UNDICI|trace-warnings'
  fi
}
# Container mode runs sandbox-user commands without `openshell sandbox exec`:
# on 0.0.116 that relay can hang and never start the command, most often
# around agent runs (docs/design/CHAD-UPGRADE-PLAN-2026-12.md). Instead, root
# docker exec enters the OpenClaw gateway's network namespace, drops to the
# sandbox user and starts from the gateway process's environment, so the proxy
# settings and the vault-injected credentials match what exec would give. With
# no gateway running (mid-restart), it exits 97 and the caller falls back.
# shellcheck disable=SC2016 # expanded by the shell inside the container
SANDBOX_USER_RUNNER='P=$(pgrep -o -f "^openclaw-gateway" || true)
[ -n "$P" ] || exit 97
exec nsenter -t "$P" -n -- setpriv --reuid="$(id -u sandbox)" --regid="$(id -g sandbox)" --init-groups \
  python3 -c "import os, sys
p = sys.argv[1]
env = dict(x.split(\"=\", 1) for x in open(\"/proc/%s/environ\" % p).read().split(\"\\0\") if \"=\" in x)
env[\"HOME\"] = \"/sandbox\"
cmd = os.environ[\"CHAD_CMD\"]
os.chdir(\"/sandbox\")
os.execvpe(\"sh\", [\"sh\", \"-c\", cmd], env)" "$P"'

sandbox_user_exec() {
  local rc
  docker exec -u 0 -e CHAD_CMD="$1" "$SANDBOX_CONTAINER" sh -c "$SANDBOX_USER_RUNNER" </dev/null
  rc=$?
  if [ "$rc" -eq 97 ]; then
    "$OPENSHELL_BIN" --gateway "$GW_NAME" sandbox exec -n "$SANDBOX_NAME" --timeout 60 -- sh -c "$1" </dev/null
    rc=$?
  fi
  return "$rc"
}

sshp() {
  if [ "$SANDBOX_MODE" = container ]; then
    sandbox_user_exec "$1" 2>&1 | grep -viE 'UNDICI|trace-warnings'
  else
    ssh -n -o BatchMode=yes -o ConnectTimeout=12 -o ServerAliveInterval=30 -o ServerAliveCountMax=4 \
      "$SSH_HOST" "$1" 2>&1 | grep -viE 'UNDICI|trace-warnings'
  fi
}

# sshp() with stdin streamed through (sshp/kx redirect </dev/null) — sandbox user.
sshin() {
  if [ "$SANDBOX_MODE" = container ]; then
    docker exec -i -u sandbox "$SANDBOX_CONTAINER" sh -c "$1" 2>&1
  else
    ssh -o BatchMode=yes -o ConnectTimeout=12 -o ServerAliveInterval=30 -o ServerAliveCountMax=4 "$SSH_HOST" "$1" 2>&1
  fi
}

wait_port_host() { # $1 port, $2 label — wait for host-tunnel port to answer 200 on /v1/models
  local code
  for _ in $(seq 1 "${3:-10}"); do
    code=$(curl -sS -o /dev/null -w '%{http_code}' -m 6 "http://127.0.0.1:$1/v1/models" 2>/dev/null)
    [ "$code" = "200" ] && {
      ok "$2 up on :$1"
      return 0
    }
    sleep 4
  done
  bad "$2 did not come up on :$1"
  return 1
}

# ── Atomic subcommands ──────────────────────────────────────────────────────
cmd_verify() {
  step "verify (binary/config drift)"
  (cd "$HERE" && ./chad-deploy.sh --verify)
}
cmd_deploy() {
  step "deploy (push binaries/config)"
  (cd "$HERE" && ./chad-deploy.sh --push "$@")
}

cmd_chown() {
  step "chown /sandbox/.openclaw → sandbox (post-restart ownership reset)"
  local n
  n=$(kx 'find /sandbox/.openclaw ! -user sandbox 2>/dev/null | wc -l' | tr -d ' ')
  if [ "${n:-0}" = "0" ]; then
    ok "already sandbox-owned"
    return 0
  fi
  warn "$n entries root-owned — chowning"
  kx 'chown -R sandbox:sandbox /sandbox/.openclaw && mkdir -p /sandbox/.openclaw/workspace/state && chown sandbox:sandbox /sandbox/.openclaw/workspace/state' >/dev/null
  n=$(kx 'find /sandbox/.openclaw ! -user sandbox 2>/dev/null | wc -l' | tr -d ' ')
  [ "${n:-1}" = "0" ] && ok "ownership fixed" || bad "still $n root-owned"
}

cmd_gbrain_fix() {
  step "gbrain-fix (ensure gbrain-bin stub the wrapper execs)"
  if kx 'test -x /usr/local/bin/gbrain-bin && echo ok' | grep -q ok; then
    ok "gbrain-bin present"
    return 0
  fi
  # The image ships the real gbrain as a bun-CLI stub; chad-setup copies it to
  # gbrain-bin so the env-injecting wrapper can wrap it. A pod restart drops the
  # copy — recreate the identical stub pointing at the image's gbrain code.
  kx 'printf "#!/bin/sh\nexec bun /usr/local/lib/gbrain/node_modules/gbrain/src/cli.ts \"\$@\"\n" > /usr/local/bin/gbrain-bin && chmod 755 /usr/local/bin/gbrain-bin && echo done' >/dev/null
  if sshp 'gbrain health 2>&1 | head -1' | grep -qiE 'health score|coverage'; then ok "gbrain-bin restored, health responds"; else bad "gbrain still not answering"; fi
}

cmd_proton_wrap() {
  step "proton-wrap (proton-tool → env-injecting wrapper over proton-tool-bin)"
  # The image ships the raw Go binary at /usr/local/bin/proton-tool; chad-setup
  # moves it to proton-tool-bin and installs a wrapper that loads PROTON_* from
  # credentials.json. A pod restart drops that, leaving email-check + the
  # proton-calendar skill failing "PROTON_USERNAME and PROTON_PASSWORD must be set".
  if kx 'head -c2 /usr/local/bin/proton-tool' | grep -q '^#!'; then
    ok "proton-tool wrapper present"
    proton_bin_current
    return 0
  fi
  local b64
  b64=$(base64 <"$HERE/sandbox-bin/proton-tool-wrapper.sh" | tr -d '\n')
  kx "[ -x /usr/local/bin/proton-tool-bin ] || cp /usr/local/bin/proton-tool /usr/local/bin/proton-tool-bin; echo '$b64' | base64 -d > /usr/local/bin/proton-tool && chmod 755 /usr/local/bin/proton-tool && echo done" >/dev/null
  # Before whoami: the first Proton call should come from the current build.
  proton_bin_current
  if sshp 'timeout 60 proton-tool whoami 2>&1' | grep -qviE 'must be set|error'; then ok "proton-tool wrapper installed, whoami OK"; else bad "proton-tool still failing (creds-sync first?)"; fi
}

# The pod image bakes the pre-2026-10-14 proton-tool (web-mail@5.0.36), which
# Proton rejects (422, Code 5003 "out of date"), and a recreated pod reverts
# /usr/local to the image. On 2026-12-17 a pod wipe put it back and email went
# down again, because runtime-bins only replaces binaries in container mode.
# Swap in the cached current build (it reads PROTON_APP_VERSION; built from
# .github/skills/proton-calendar, see BUILD.md) whenever the pod has the old one.
# This only sticks before the container's first Proton call: OpenShell pins an
# egress binary's hash on first use and then denies a changed file. recover runs
# proton-wrap before anything else talks to Proton, so after a wipe it holds;
# on a pod that already used the old build, restart the container first.
proton_bin_current() {
  local cache="$RUNTIME_CACHE/proton-tool-bin"
  if kx 'grep -a -c PROTON_APP_VERSION /usr/local/bin/proton-tool-bin 2>/dev/null' | grep -q '^[1-9]'; then
    return 0
  fi
  if [ ! -f "$cache" ] || ! grep -a -q PROTON_APP_VERSION "$cache"; then
    bad "proton-tool-bin is the retired web-mail@5.0.36 build and $cache is missing or also old: build it (BUILD.md) for linux/arm64"
    return 1
  fi
  put_into_sandbox "$cache" /tmp/proton-tool-bin.new \
    && kx 'install -m 755 -o 0 -g 0 /tmp/proton-tool-bin.new /usr/local/bin/proton-tool-bin && rm -f /tmp/proton-tool-bin.new && echo y' | grep -q y \
    && ok "proton-tool-bin replaced with the current build ($(shasum -a 256 "$cache" | cut -c1-12))" \
    || bad "could not install $cache into the sandbox"
}

cmd_handshake_sync() {
  step "handshake-sync (point the openshell StatefulSet at the chad pod's SSH handshake secret)"
  # A cluster restart makes K3s re-reconcile the openshell Helm chart, which
  # rotates OPENSHELL_SSH_HANDSHAKE_SECRET on the StatefulSet; the long-lived chad
  # pod keeps its old value, so `ssh openshell-chad` (and every sshp step) fails.
  local pod sts v
  K() { docker exec "$DOCKER_HOST" kubectl -n "$K8S_NS" "$@"; }
  v=$(K exec "$POD" -- printenv OPENSHELL_SSH_HANDSHAKE_SECRET 2>/dev/null)
  [ -n "$v" ] || {
    bad "could not read the chad pod's handshake secret"
    return 1
  }
  pod=$(printf '%s' "$v" | shasum | cut -c1-10)
  sts=$(K get statefulset openshell -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="OPENSHELL_SSH_HANDSHAKE_SECRET")].value}' | shasum | cut -c1-10)
  if [ "$pod" = "$sts" ]; then
    ok "handshake secrets already match"
    return 0
  fi
  K set env statefulset/openshell OPENSHELL_SSH_HANDSHAKE_SECRET="$v" >/dev/null
  K rollout status statefulset/openshell --timeout=180s >/dev/null 2>&1
  ssh -n -o BatchMode=yes -o ConnectTimeout=20 "$SSH_HOST" true 2>/dev/null && ok "secret re-synced, ssh OK" || bad "secret re-synced but ssh still failing"
}

cmd_cli_mtls() {
  step "cli-mtls (restore host openshell CLI certs for the 0.0.20 cluster gateway)"
  # Re-enrolling the 'nemoclaw' gateway against a 0.0.116 gateway (cutover)
  # overwrites ~/.config/openshell/gateways/nemoclaw/mtls; the cluster's own
  # client bundle lives in the in-cluster secret openshell-client-tls.
  # Verifies against the live :8080 gateway before swapping; backs up first.
  local D T k B
  D="$HOME/.config/openshell/gateways/nemoclaw/mtls"
  T=$(mktemp -d)
  chmod 700 "$T"
  for k in ca.crt tls.crt tls.key; do
    docker exec "$DOCKER_HOST" kubectl get secret -n "$K8S_NS" openshell-client-tls \
      -o "jsonpath={.data.${k//./\\.}}" | base64 -d >"$T/$k"
  done
  if ! echo | openssl s_client -connect 127.0.0.1:8080 -CAfile "$T/ca.crt" \
    -cert "$T/tls.crt" -key "$T/tls.key" 2>/dev/null | grep -q 'Verify return code: 0'; then
    rm -rf "$T"
    bad "cluster client bundle does not verify against :8080 — not swapping"
    return 1
  fi
  B="$D.bak-$(date +%Y%m%d%H%M%S)"
  cp -Rp "$D" "$B"
  install -m 644 "$T/ca.crt" "$D/ca.crt"
  install -m 644 "$T/tls.crt" "$D/tls.crt"
  install -m 600 "$T/tls.key" "$D/tls.key"
  rm -rf "$T"
  ok "restored (previous certs → $B)"
}

cmd_gbrain_dims() {
  step "gbrain-dims (content_chunks.embedding → vector(2048), drop hnsw; refuses if embedded)"
  # nemotron-3-embed-1b emits 2048d; pgvector HNSW caps at 2000. A fresh
  # `gbrain init` recreates vector(1536)+hnsw, so every embed then fails
  # "expected 1536 dimensions, not 2048". Bun resolves bare imports relative to
  # the script file and the gbrain package dir is root-owned → absolute imports.
  local P=/usr/local/lib/gbrain/node_modules/@electric-sql/pglite/dist
  sshin "cat > /tmp/gbrain-dim2048.mjs" >/dev/null <<EOF
import { PGlite } from "$P/index.js";
import { vector } from "$P/vector/index.js";
import { pg_trgm } from "$P/contrib/pg_trgm.js";
const db = await PGlite.create({ dataDir: "/sandbox/.gbrain/brain.pglite", extensions: { vector, pg_trgm } });
const typ = async () => (await db.query("SELECT format_type(a.atttypid, a.atttypmod) t FROM pg_attribute a WHERE a.attrelid='content_chunks'::regclass AND a.attname='embedding'")).rows[0]?.t;
const before = await typ();
if (before === "vector(2048)") { console.log("already vector(2048)"); await db.close(); process.exit(0); }
const n = (await db.query("SELECT count(*)::int c FROM content_chunks WHERE embedding IS NOT NULL")).rows[0].c;
if (n > 0) { console.error("refusing: " + n + " chunks already embedded"); process.exit(1); }
for (const r of (await db.query("SELECT indexname FROM pg_indexes WHERE tablename='content_chunks' AND indexdef ILIKE '%hnsw%'")).rows) await db.exec('DROP INDEX IF EXISTS "' + r.indexname + '"');
await db.exec("ALTER TABLE content_chunks ALTER COLUMN embedding TYPE vector(2048)");
console.log(before + " -> " + (await typ()));
await db.close();
EOF
  local out
  out=$(sshp 'bun /tmp/gbrain-dim2048.mjs')
  case "$out" in
    *"vector(2048)"*) ok "$out" ;;
    *) bad "${out:-no output}" ;;
  esac
}

cmd_restart_shim() {
  step "restart-shim (+ refresh allowlist, wait :$SHIM_PORT)"
  if [ "$SANDBOX_MODE" = container ]; then
    # Container model: the shim runs in-container and is exposed to the host via
    # `openshell forward service` (not an SSH tunnel + launchd watchdog). Bounce the
    # in-container shim; host serving/forward is managed separately (not here).
    # No launchd watchdog relaunches it here (2026-10-19 rehearsal: bounced shim
    # stayed dead), so relaunch it ourselves with the pod watchdog's env.
    local list key up
    list="$(python3 -c "import json;v=json.load(open('$HOST_CREDS')).get('CHAD_OPERATOR_ALLOWLIST','');print(','.join(v) if isinstance(v,list) else v)" 2>/dev/null || true)"
    key="$(python3 -c "import json;print(json.load(open('$HOST_CREDS')).get('CHAD_SHIM_API_KEY',''))" 2>/dev/null || true)"
    sshp "pkill -9 -f chad-shim.py 2>/dev/null; s=/sandbox/.openclaw-data/bin/chad-shim.py; [ -x \$s ] || s=/usr/local/bin/chad-shim.py; HOME=/sandbox CHAD_OPERATOR_ALLOWLIST='$list' CHAD_SHIM_API_KEY='$key' setsid nohup \$s >/tmp/chad-shim.log 2>&1 </dev/null & true" >/dev/null
    for _ in $(seq 1 15); do
      up=$(sshp "curl -s -o /dev/null -w '%{http_code}' -m 4 http://127.0.0.1:$SHIM_PORT/v1/models 2>/dev/null")
      [ "$up" = 200 ] && break
      sleep 2
    done
    [ "$up" = 200 ] && ok "in-container shim up on :$SHIM_PORT" || bad "in-container shim not answering on :$SHIM_PORT (see /tmp/chad-shim.log)"
    dim "host serving: openshell -g $GW_NAME forward service --target-port $SHIM_PORT --local 127.0.0.1:$SHIM_PORT $SANDBOX_NAME"
    return 0
  fi
  sshp "pkill -9 -f chad-shim.py 2>/dev/null; true" >/dev/null
  launchctl kickstart -k "$GUI/dev.nemoclaw.chad-shim-watchdog" 2>/dev/null || true
  wait_port_host "$SHIM_PORT" "shim"
}

cmd_bonjour_off() {
  step "bonjour-off (the mDNS plugin crashes the pod gateway ~20s after start → 1006)"
  if sshp 'openclaw plugins list 2>/dev/null | grep -i bonjour | grep -qi disabled && echo d'; then
    ok "bonjour already disabled"
    return 0
  fi
  sshp 'openclaw plugins disable bonjour 2>&1 | grep -i disabled | head -1' >/dev/null
  ok "bonjour disabled (gateway restart applies it)"
}

cmd_gbrain_config() {
  step "gbrain-config (verify /sandbox/.gbrain embed model + OpenRouter key)"
  # gbrain >= 0.60 keeps its own config.json (init no longer clobbers it) and
  # reads OPENROUTER_API_KEY from the env, which gbrain-wrapper.sh exports from
  # /sandbox/.nemoclaw/credentials.json (needs creds-sync first). The embed
  # model is fixed at init/migrate time: openrouter:openai/text-embedding-3-small
  # @ 1536 since 2026-12-22 (nemotron-3.5-embed-1b/8b DEGRADED, the other NVIDIA
  # embed models "not found for account").
  # Changing the model is `gbrain migrate embeddings`, never a config edit.
  sshp 'python3 - <<PY
import json,os
c=json.load(open("/sandbox/.gbrain/config.json"))
k=os.path.exists("/sandbox/.nemoclaw/credentials.json") and json.load(open("/sandbox/.nemoclaw/credentials.json")).get("OPENROUTER_API_KEY","")
print("embedding_model:",c.get("embedding_model"),"dims:",c.get("embedding_dimensions"),"key_set:",bool(k))
PY'
}

cmd_skills_register() {
  step "skills-register (skills.load.extraDirs → Chad's skill dir; a restart drops it)"
  local cur
  cur=$(sshp 'python3 -c "import json;print(json.load(open(\"/sandbox/.openclaw/openclaw.json\")).get(\"skills\",{}).get(\"load\",{}).get(\"extraDirs\"))"')
  if echo "$cur" | grep -q "openclaw-data/skills"; then
    ok "extraDirs already set"
    return 0
  fi
  sshp 'openclaw config set skills.load.extraDirs --strict-json "[\"/sandbox/.openclaw-data/skills\"]" 2>&1 | grep -i updated | head -1' >/dev/null
  ok "extraDirs set (gateway restart applies it)"
}

# Bundled skills and plugins Chad has no use for: each adds text to every
# prompt. Turned off, not removed (set enabled=true to bring one back). The
# setting lives in openclaw.json, which a pod wipe resets, so recover reapplies it.
CHAD_SKILLS_OFF="${CHAD_SKILLS_OFF:-weather node-connect taskflow taskflow-inbox-triage skill-creator healthcheck}"
CHAD_PLUGINS_OFF="${CHAD_PLUGINS_OFF:-phone-control talk-voice}"

# Prints the skill/plugin keys that are not yet off, e.g. "skills.entries.weather".
skills_trim_pending() {
  sshp "python3 -c \"
import json, sys
c = json.load(open('/sandbox/.openclaw/openclaw.json'))
for kind, names in (('skills', sys.argv[1].split()), ('plugins', sys.argv[2].split())):
    entries = (c.get(kind) or {}).get('entries') or {}
    for n in names:
        if (entries.get(n) or {}).get('enabled') is not False:
            print(kind + '.entries.' + n)
\" '$CHAD_SKILLS_OFF' '$CHAD_PLUGINS_OFF'" | grep -E '^(skills|plugins)\.entries\.[A-Za-z0-9_-]+$'
}

cmd_skills_trim() {
  step "skills-trim (unused bundled skills/plugins off; a wipe resets them)"
  local pending key n=0
  pending=$(skills_trim_pending)
  if [ -z "$pending" ]; then
    ok "all $(($(wc -w <<<"$CHAD_SKILLS_OFF") + $(wc -w <<<"$CHAD_PLUGINS_OFF"))) already off"
    return 0
  fi
  for key in $pending; do
    sshp "openclaw config set $key.enabled false 2>&1 | grep -i updated | head -1" >/dev/null
    n=$((n + 1))
  done
  pending=$(skills_trim_pending)
  if [ -z "$pending" ]; then
    ok "$n turned off (gateway restart applies it)"
  else
    warn "still on: $(tr '\n' ' ' <<<"$pending")"
  fi
}

# chad-webui-mcp exposes chad-webui as native webui__* tools; the openwebui
# skill tells Chad to use them. Registration lives only in openclaw.json, and
# nothing re-created it after the 2026-10-14 rewrite, so Chad lost every
# OpenWebUI tool (calendar/notes/automations/memories) without any error.
cmd_mcp_register() {
  step "mcp-register (mcp.servers.webui → chad-webui-mcp; a config rewrite drops it)"
  local cur
  cur=$(sshp 'python3 -c "import json;print(json.load(open(\"/sandbox/.openclaw/openclaw.json\")).get(\"mcp\",{}).get(\"servers\",{}).get(\"webui\",{}).get(\"command\",\"\"))"')
  if echo "$cur" | grep -q "chad-webui-mcp"; then
    ok "webui MCP server already registered"
    return 0
  fi
  sshp 'openclaw mcp set webui "{\"command\":\"/sandbox/.openclaw-data/bin/chad-webui-mcp\"}" 2>&1 | grep -v -e UNDICI -e trace-warnings | tail -1' >/dev/null
  ok "webui MCP server registered (gateway restart loads its tools)"
}

# Adds the embedder's input_type and makes capture/recall see the person's own
# words; see the script. Prints "patched" when the plugin is (or already was) good.
memory_plugin_patch() {
  kx "echo $(base64 <"$HERE/chad-memory/patch-plugin.py" | tr -d '\n') | base64 -d | python3 -"
}

# Container sandboxes (OpenClaw 2026.10+): memory-lancedb is a separate npm
# package, not in the image. Its bundle (plugin + LanceDB's native library,
# built by chad-memory/build-runtime.sh) goes to a root-owned directory and is
# loaded from there by path. Data lives under /sandbox/.openclaw: the container
# policy keeps /sandbox/.openclaw-data read-only.
MEMORY_RUNTIME_DIR=/usr/local/lib/chad-plugins/memory-lancedb
MEMORY_PLUGIN_PKG="$MEMORY_RUNTIME_DIR/node_modules/@openclaw/memory-lancedb"
MEMORY_PLUGIN_VERSION=2026.10.5
MEMORY_DB_CONTAINER=/sandbox/.openclaw/memory/lancedb
# memory-lancedb's embedder (pod and container mode). Since 2026-12-22 OpenRouter's
# openai/text-embedding-3-small @ 1536, like gbrain: NVIDIA's nemotron-3.5-embed
# models answer 400 DEGRADED and its other embed models are not found for the
# account. The key comes from the sandbox's credentials.json (creds-sync).
MEMORY_EMBED_MODEL=openai/text-embedding-3-small
MEMORY_EMBED_BASE=https://openrouter.ai/api/v1
MEMORY_EMBED_DIMS=1536
MEMORY_EMBED_KEY=OPENROUTER_API_KEY

memory_runtime_install() {
  if kx "grep -q '\"version\": *\"$MEMORY_PLUGIN_VERSION\"' $MEMORY_PLUGIN_PKG/package.json && test -f $MEMORY_RUNTIME_DIR/node_modules/@lancedb/lancedb-linux-arm64-gnu/lancedb.linux-arm64-gnu.node && echo y" | grep -q y; then
    return 0
  fi
  local tgz="$RUNTIME_CACHE/memory-lancedb.tgz"
  if [ ! -f "$tgz.sha256" ] || ! (cd "$RUNTIME_CACHE" && shasum -a 256 -c memory-lancedb.tgz.sha256 >/dev/null 2>&1); then
    bad "memory-lancedb bundle missing or not matching its .sha256 in $RUNTIME_CACHE — build it with chad-memory/build-runtime.sh"
    return 1
  fi
  docker exec -i -u 0 "$SANDBOX_CONTAINER" sh -c "rm -rf $MEMORY_RUNTIME_DIR && mkdir -p ${MEMORY_RUNTIME_DIR%/*} && tar xzf - --no-same-owner -C ${MEMORY_RUNTIME_DIR%/*}" <"$tgz" || {
    bad "memory-lancedb bundle did not install"
    return 1
  }
}

memory_register_container() {
  local cur out
  memory_runtime_install || return 0
  out=$(memory_plugin_patch | tail -1)
  if [ "$out" != patched ]; then
    bad "memory-lancedb left as is: ${out:-no answer from the sandbox}"
    return 0
  fi
  # Same embedder as pod mode (MEMORY_EMBED_*): OpenRouter text-embedding-3-small
  # @ 1536. NVIDIA's embed models are DEGRADED or not found for the account, so
  # the inference provider's stand-in key no longer helps. The OpenRouter key is
  # read inside the container from credentials.json (creds-sync writes it there);
  # it never crosses the host command line. The gbrain preset's
  # chad_memory_openrouter_embeddings rule lets node POST /api/v1/embeddings.
  out=$(sshp "python3 - $MEMORY_EMBED_KEY $MEMORY_EMBED_MODEL $MEMORY_EMBED_BASE $MEMORY_EMBED_DIMS $MEMORY_PLUGIN_PKG $MEMORY_DB_CONTAINER <<'PY'
import json, os, subprocess, sys
kname, model, base, dims, pkg, dbpath = sys.argv[1:7]
key = os.environ.get(kname)
if not key:
    try:
        key = json.load(open('/sandbox/.nemoclaw/credentials.json')).get(kname)
    except (OSError, ValueError):
        key = None
if not key:
    print('no ' + kname + ' in the container (run creds-sync)'); raise SystemExit
c = json.load(open('/sandbox/.openclaw/openclaw.json'))
p = c.get('plugins') or {}
paths = list((p.get('load') or {}).get('paths') or [])
cfg = {'embedding': {'apiKey': key, 'model': model, 'baseUrl': base, 'dimensions': int(dims)},
       'dbPath': dbpath, 'autoCapture': True, 'autoRecall': True}
want = {'enabled': True, 'hooks': {'allowConversationAccess': True}, 'config': cfg}
cur = (p.get('entries') or {}).get('memory-lancedb')
if pkg in paths and cur == want and (p.get('slots') or {}).get('memory') == 'memory-lancedb':
    print('already'); raise SystemExit
sets = [('plugins.entries.memory-lancedb', want), ('plugins.slots.memory', 'memory-lancedb')]
if pkg not in paths:
    sets.insert(0, ('plugins.load.paths', paths + [pkg]))
ok = all(subprocess.run(['openclaw', 'config', 'set', k, json.dumps(v), '--strict-json'],
                        capture_output=True).returncode == 0 for k, v in sets)
print('registered' if ok else 'failed')
PY")
  case "$(printf '%s\n' "$out" | tail -1)" in
    already) ok "memory-lancedb already enabled" ;;
    registered) ok "memory-lancedb $MEMORY_PLUGIN_VERSION enabled (the gateway hot-reloads it)" ;;
    *) bad "memory-lancedb registration failed: $(printf '%s\n' "$out" | tail -1)" ;;
  esac
}

cmd_memory_register() {
  step "memory-register (memory slot → memory-lancedb: auto-recall + autoCapture)"
  # memory-lancedb was silently off from before 2026-10-12 to 2026-10-19 (config
  # rewrites drop plugin entries, like mcp.servers.webui). It takes the exclusive
  # memory slot from memory-core. Off again from 2026-11-23: NVIDIA retired
  # nemotron-3-embed-1b, and gbrain's config no longer holds the API key.
  # Empty from 2026-12-19: nemotron-3.5-embed-1b DEGRADED; moved to OpenRouter.
  if [ "$SANDBOX_MODE" = container ]; then
    memory_register_container
    return 0
  fi
  local cur out
  out=$(memory_plugin_patch | tail -1)
  if [ "$out" != patched ]; then
    bad "memory-lancedb left as is: ${out:-no answer from the sandbox}"
    return 0
  fi
  cur=$(sshp 'python3 -c "import json;p=json.load(open(\"/sandbox/.openclaw/openclaw.json\")).get(\"plugins\",{});e=p.get(\"entries\",{}).get(\"memory-lancedb\",{});c=e.get(\"config\",{});print(e.get(\"enabled\"),(p.get(\"slots\") or {}).get(\"memory\"),bool(c.get(\"autoCapture\")),c.get(\"embedding\",{}).get(\"model\"))"')
  if [ "$cur" = "True memory-lancedb True $MEMORY_EMBED_MODEL" ]; then
    ok "memory-lancedb already enabled"
    return 0
  fi
  out=$(sshp "python3 - $MEMORY_EMBED_KEY $MEMORY_EMBED_MODEL $MEMORY_EMBED_BASE $MEMORY_EMBED_DIMS "'<<"PY"
import json, os, subprocess, sys
kname, model, base, dims = sys.argv[1:5]
k = os.environ.get(kname) or json.load(open("/sandbox/.nemoclaw/credentials.json"))[kname]
cfg = {"embedding": {"apiKey": k, "model": model, "baseUrl": base, "dimensions": int(dims)},
       "dbPath": "/sandbox/.openclaw-data/memory/lancedb",
       "autoCapture": True, "autoRecall": True}
ok = all(subprocess.run(c, capture_output=True).returncode == 0 for c in (
    ["openclaw", "config", "set", "plugins.entries.memory-lancedb.config", json.dumps(cfg), "--strict-json"],
    ["openclaw", "plugins", "enable", "memory-lancedb"]))
print("registered" if ok else "failed")
PY')
  # Judge by the result: this used to report success when the key lookup crashed.
  if [ "$(printf '%s\n' "$out" | tail -1)" = registered ]; then
    ok "memory-lancedb enabled (gateway restart loads it)"
  else
    bad "memory-lancedb registration failed — no long-term recall"
  fi
}

cmd_restart_gateway() {
  step "restart-gateway (wait :$GW_PORT)"
  if [ "$SANDBOX_MODE" = container ]; then
    # Container self-supervises its gateway (nemoclaw-start + the #38 convergence
    # respawn). Do NOT pkill it — killing the gateway kills the container's main
    # process (exit 137). Just verify it is listening on its loopback dashboard port.
    local p
    p=$(sshp "ss -tln 2>/dev/null | grep -qE ':1879[0-9]' && echo yes || echo no")
    [ "$p" = yes ] && ok "gateway listening (container self-supervised)" \
      || warn "gateway not listening in container — inspect nemoclaw-start log"
    return 0
  fi
  kx 'pkill -9 -f "openclaw.*gateway" 2>/dev/null; pkill -9 -f openclaw-gateway 2>/dev/null; true' >/dev/null
  launchctl kickstart -k "$GUI/dev.nemoclaw.chad-gateway-watchdog" 2>/dev/null || true
  local up
  for _ in $(seq 1 12); do
    up=$(sshp "ss -tln 2>/dev/null | grep -q ':$GW_PORT' && echo yes || echo no")
    [ "$up" = "yes" ] && {
      ok "gateway listening on :$GW_PORT"
      return 0
    }
    sleep 5
  done
  bad "gateway did not bind :$GW_PORT"
}

cmd_creds_sync() {
  step "creds-sync (host creds → pod /sandbox/.nemoclaw/credentials.json, filtered)"
  # Mirror chad-setup.sh: push only the keys the pod actually needs. A pod
  # restart drops this file, which breaks gh operations (restore/backup) and
  # gbrain embeds (NVIDIA_API_KEY). Streamed over stdin — never on argv/ps.
  [ -f "$HOST_CREDS" ] || {
    bad "host creds not found: $HOST_CREDS"
    return 1
  }
  local filtered
  filtered="$(python3 -c "
import json,sys
keep=['PROTON_USERNAME','PROTON_PASSWORD','GITHUB_TOKEN','BRAVE_API_KEY','NVIDIA_API_KEY','OPENROUTER_API_KEY','ANTHROPIC_API_KEY','NEMOCLAW_INVOKER_TOKEN','OPENWEBUI_API_KEY','CF_ACCESS_CLIENT_ID','CF_ACCESS_CLIENT_SECRET','CHAD_STATE_REPO','GOOGLE_API_KEY']
src=json.load(open('$HOST_CREDS'))
json.dump({k:src[k] for k in keep if k in src}, sys.stdout)
" 2>/dev/null)"
  [ -n "$filtered" ] || {
    bad "could not build filtered creds"
    return 1
  }
  local _cwrite="mkdir -p /sandbox/.nemoclaw && cat > /sandbox/.nemoclaw/credentials.json && chmod 600 /sandbox/.nemoclaw/credentials.json && chown sandbox:sandbox /sandbox/.nemoclaw/credentials.json 2>/dev/null; echo ok"
  local _cok=0
  if [ "$SANDBOX_MODE" = container ]; then
    # Container model: stream over `docker exec -i -u 0` (sshp redirects </dev/null).
    printf '%s' "$filtered" | docker exec -i -u 0 "$SANDBOX_CONTAINER" sh -c "$_cwrite" >/dev/null 2>&1 && _cok=1
  else
    printf '%s' "$filtered" | ssh -o BatchMode=yes -o ConnectTimeout=12 "$SSH_HOST" "$_cwrite" >/dev/null 2>&1 && _cok=1
  fi
  [ "$_cok" = 1 ] \
    && ok "pod credentials.json written ($(printf '%s' "$filtered" | python3 -c 'import json,sys;print(len(json.load(sys.stdin)))') keys)" \
    || bad "failed to write pod credentials.json"
}

cmd_gh_auth() {
  step "gh-auth (sandbox gh hosts.yml from GITHUB_TOKEN — github/gh-issues skills)"
  # `gh auth login --with-token` rejects chad's classic PAT (no read:org), and the
  # openclaw exec tool strips GH_TOKEN from the env — so write gh's own hosts.yml.
  # Token is read inside the sandbox; it never transits the host command line.
  sshp 'python3 - <<EOF
import json, os
t = json.load(open("/sandbox/.nemoclaw/credentials.json")).get("GITHUB_TOKEN", "")
if t:
    d = "/sandbox/.config/gh"; os.makedirs(d, exist_ok=True); p = d + "/hosts.yml"
    open(p, "w").write("github.com:\n    oauth_token: %s\n    git_protocol: https\n" % t); os.chmod(p, 0o600)
EOF' >/dev/null
  local who
  who=$(sshp 'env -u GH_TOKEN -u GITHUB_TOKEN gh api user --jq .login 2>/dev/null')
  [[ "$who" =~ ^[A-Za-z0-9-]+$ ]] && ok "gh authenticated as $who" || bad "gh not authenticated (GITHUB_TOKEN missing/invalid?)"
}

cmd_restore_data() {
  step "restore-data (chad-restore-from-github: workspace/memory/gbrain/cron)"
  # A container/pod restart wipes the image layer (bin/, cron store) but /sandbox
  # data often survives. Restoring then REPLACES the live brain with the older
  # GitHub snapshot — only do it when the state is actually gone, or on FORCE.
  # Page count, not size: an empty PGLite brain is already ~39M on disk.
  local gb idn
  gb=$(sshp 'timeout 180 gbrain stats 2>&1 | sed -n "s/^Pages: *//p" | head -1')
  idn=$(sshp 'test -s /sandbox/.openclaw/workspace/IDENTITY.md && echo y')
  if [ "${CHAD_FORCE_RESTORE:-0}" != 1 ] && [[ "$gb" =~ ^[0-9]+$ ]] && [ "$gb" -gt 0 ] && [ "$idn" = y ]; then
    ok "state survived (gbrain ${gb} pages + identity) — skipping restore (CHAD_FORCE_RESTORE=1 to override)"
    return 0
  fi
  warn "overwrites pod workspace state from the chad-state backup"
  # A wiped pod has the restore script baked into its image, months old: on
  # 2026-12-19 that copy failed to import the brain, hid why, and exited 0.
  # Only these two: a full deploy before the restore would be overwritten by it.
  local f
  for f in scripts/sandbox-bin/gbrain-wrapper.sh scripts/chad-restore-from-github.sh; do
    cmd_deploy --file "$f" >/dev/null || warn "could not push $f — the image's older copy will run"
  done
  local out rc
  # shellcheck disable=SC2016 # expands in the sandbox
  out=$(sshp 'chad-restore-from-github >/tmp/chad-restore.log 2>&1; rc=$?; tail -20 /tmp/chad-restore.log; echo "restore-rc=$rc"')
  printf '%s\n' "$out" | grep -v '^restore-rc=' | sed 's/^/  /'
  rc=$(printf '%s\n' "$out" | sed -n 's/^restore-rc=//p' | tail -1)
  if [ "${rc:-1}" = 0 ]; then
    ok "restore-data done"
  else
    bad "restore-data failed (exit ${rc:-unknown}) — recover will not mark the sandbox recovered until the brain has pages"
  fi
}

# Fetch one [runtime] file from chad-state into /sandbox/.openclaw-data/<rel>.
# Uses the host GITHUB_TOKEN (classic ghp_; the gh CLI is Supachad and can't
# read the repo). Repo paths mirror the relative path under .openclaw-data.
fetch_state_file() {
  local rel="$1" tok repo
  tok=$(python3 -c "import json;print(json.load(open('$HOST_CREDS')).get('GITHUB_TOKEN',''))" 2>/dev/null)
  repo=$(python3 -c "import json;print(json.load(open('$HOST_CREDS')).get('CHAD_STATE_REPO','tantodefi/chad-state'))" 2>/dev/null)
  curl -fsS -m 20 -H "Authorization: token $tok" -H 'Accept: application/vnd.github.raw' \
    "https://api.github.com/repos/$repo/contents/$rel" 2>/dev/null \
    | sshin "d='/sandbox/.openclaw-data/$rel'; mkdir -p \"\$(dirname \"\$d\")\" && cat >\"\$d.part\" && if [ -s \"\$d.part\" ]; then mv \"\$d.part\" \"\$d\"; else rm -f \"\$d.part\"; fi" >/dev/null
  # A failed download must not leave an empty file behind (it would mask the gap).
  [ "$(sshp "test -s '/sandbox/.openclaw-data/$rel' && echo y")" = y ]
}

cmd_restore_runtime() {
  step "restore-runtime (missing [runtime] + identities/ + workspace files only — never overwrites live state)"
  # restore-data is skipped when the brain survived, but the small config files
  # on the wiped layer still vanish: 2026-10-14 lost auto-actions.json (the
  # action-gate policy → every action fell through to block), queue/budget.json,
  # queue/tasks.jsonl and memory/feedback-proposals.md.
  local manifest="$HERE/chad-workspace-files.txt" rel missing=0 got=0
  while IFS= read -r rel; do
    [ "$(sshp "test -e '/sandbox/.openclaw-data/$rel' && echo y")" = y ] && continue
    missing=$((missing + 1))
    if fetch_state_file "$rel"; then
      got=$((got + 1))
      ok "restored $rel"
    else
      warn "$rel missing and not in chad-state"
    fi
  done < <(sed -n '/^\[runtime\]/,/^\[/p' "$manifest" | sed 's/#.*//;s/[[:space:]]*$//' | grep -vE '^\[|^$')
  [ "$missing" -eq 0 ] && ok "all [runtime] files present"
  # Workspace: MEMORY.md + memory/ history live on the wiped layer too (the
  # 2026-10-14 reboot lost MEMORY.md and 109 daily notes while IDENTITY.md
  # etc. survived). Pull workspace/ once and copy with no-clobber, so live
  # files (today's notes, identity) are never overwritten.
  # One exception: a persona file that is still OpenClaw's stock template is
  # not live state. It makes restore-data report "state survived" and blocks
  # the no-clobber copy, so replace it (2026-12-18: an old full backup unpacked
  # over /sandbox left stock files that recover then kept).
  # Plus an explicit ALLOWLIST of [runtime-dirs]. NOT the whole section: the
  # backup only adds/updates, never deletes, so a no-clobber copy of agents/,
  # state/experiments/ or skills/ resurrects things removed on purpose (April
  # session logs, May "active" experiments, stale skill scripts — seen
  # 2026-10-15). identities/ = the per-operator persona chad-shim prepends to
  # every turn; it went missing on 2026-10-14.
  local tok repo tmpd before after d dirs=(identities) inc=(--include='*/workspace/*' --exclude='._*')
  for d in "${dirs[@]}"; do inc+=(--include="*/$d/*"); done
  tok=$(python3 -c "import json;print(json.load(open('$HOST_CREDS')).get('GITHUB_TOKEN',''))" 2>/dev/null)
  repo=$(python3 -c "import json;print(json.load(open('$HOST_CREDS')).get('CHAD_STATE_REPO','tantodefi/chad-state'))" 2>/dev/null)
  tmpd=$(mktemp -d)
  # bsdtar exits non-zero when an --include matches nothing (an empty
  # runtime dir isn't in the backup), so judge success by what was extracted.
  curl -fsSL -m 120 -H "Authorization: token $tok" "https://api.github.com/repos/$repo/tarball/main" 2>/dev/null \
    | tar xz -C "$tmpd" --strip-components=1 "${inc[@]}" 2>/dev/null
  if [ -d "$tmpd/workspace" ]; then
    local swapped
    before=$(sshp 'find /sandbox/.openclaw/workspace -type f | wc -l')
    # shellcheck disable=SC2016 # expands in the sandbox
    COPYFILE_DISABLE=1 tar czf - --no-xattrs -C "$tmpd" workspace | base64 \
      | sshin 'rm -rf /tmp/ws-restore && mkdir -p /tmp/ws-restore && base64 -d | tar xzf - -C /tmp/ws-restore && cp -Rn /tmp/ws-restore/workspace/. /sandbox/.openclaw/workspace/; rm -f /tmp/ws-swapped
        for f in SOUL.md IDENTITY.md USER.md TOOLS.md AGENTS.md; do
          t=/usr/local/lib/node_modules/openclaw/docs/reference/templates/$f; new=/tmp/ws-restore/workspace/$f; live=/sandbox/.openclaw/workspace/$f
          [ -r "$t" ] && [ -s "$new" ] && [ -f "$live" ] || continue
          stock=$(awk "NR==1 && /^---/ {f=1; next} f && /^---/ {f=0; next} !f && (seen || NF) {seen=1; print}" "$t")
          [ "$(cat "$live")" = "$stock" ] && [ "$(cat "$new")" != "$stock" ] || continue
          cp "$new" "$live.part" && mv "$live.part" "$live" && echo "$f" >>/tmp/ws-swapped
        done
        rm -rf /tmp/ws-restore' >/dev/null
    swapped=$(sshp 'cat /tmp/ws-swapped 2>/dev/null; rm -f /tmp/ws-swapped' | tr '\n' ' ')
    [ -n "${swapped// /}" ] && ok "workspace: replaced stock templates with the chad-state copies: $swapped"
    after=$(sshp 'find /sandbox/.openclaw/workspace -type f | wc -l')
    if [[ "$before" =~ ^[0-9]+$ && "$after" =~ ^[0-9]+$ ]]; then
      [ "$after" -gt "$before" ] && ok "workspace: restored $((after - before)) missing files (no-clobber)" || ok "workspace: nothing missing"
    else
      warn "workspace restore ran but file counts unreadable"
    fi
    for d in "${dirs[@]}"; do
      [ -d "$tmpd/$d" ] || continue
      before=$(sshp "find '/sandbox/.openclaw-data/$d' -type f 2>/dev/null | wc -l")
      COPYFILE_DISABLE=1 tar czf - --no-xattrs -C "$tmpd" "$d" | base64 \
        | sshin "rm -rf /tmp/rd-restore && mkdir -p /tmp/rd-restore '/sandbox/.openclaw-data/$d' && base64 -d | tar xzf - -C /tmp/rd-restore && cp -Rn '/tmp/rd-restore/$d/.' '/sandbox/.openclaw-data/$d/' && rm -rf /tmp/rd-restore" >/dev/null
      after=$(sshp "find '/sandbox/.openclaw-data/$d' -type f 2>/dev/null | wc -l")
      [[ "$before" =~ ^[0-9]+$ && "$after" =~ ^[0-9]+$ && "$after" -gt "$before" ]] && ok "$d/: restored $((after - before)) missing files (no-clobber)"
    done
  else
    warn "workspace/ not fetched from $repo — skipped"
  fi
  rm -rf "$tmpd"
  sshp "chown sandbox:sandbox -R /sandbox/.openclaw-data/queue /sandbox/.openclaw-data/memory /sandbox/.openclaw-data/identities 2>/dev/null; true" >/dev/null
  [ "$got" -gt 0 ] && dim "restored $got of $missing from chad-state"
  return 0
}

cmd_cron_reload() {
  step "cron-reload (re-register crons from restored jobs.json)"
  if rehearsal_with_live_pod; then
    # A rehearsal sandbox with Chad's crons is a second Chad: it ran a cron on
    # 2026-10-20 when chad-next was restarted. Register them at the cutover.
    warn "cron-reload skipped: live Chad still runs on the pod (rehearsal sandbox must not run crons)"
    return 0
  fi
  if [ "$(sshp "test -s $CRON_JOBS && echo y")" != y ]; then
    if fetch_state_file cron/jobs.json; then ok "jobs.json missing — fetched from chad-state"; else bad "jobs.json missing and fetch from chad-state failed"; fi
  fi
  sshp 'chad-cron-reload 2>&1 | tail -8'
}

cmd_chat_prune() {
  step "chat-prune (drop brain pages for chats deleted in OpenWebUI)"
  # The chad-state backup only adds, never deletes, so restore-data brings back
  # every chat page pruned since (2026-10-19: 1,935 deleted on 10-15 came back).
  # Guarded in the script: refuses on an empty webui.db, keeps archived chats.
  if [ "$SANDBOX_MODE" = container ]; then
    # chad-webui-ingest.py reaches the sandbox over `ssh $CHAD_SSH_HOST` (the
    # pod); in container mode that would prune the WRONG brain. Skip until the
    # ingest gets a container transport (#43).
    warn "chat-prune skipped in container mode (ingest is pod-ssh only)"
    return 0
  fi
  if python3 "$HERE/openwebui/chad-webui-ingest.py" --prune-deleted --apply 2>&1 | sed 's/^/  /'; then
    ok "chat-prune done"
  else
    warn "chat-prune failed (continuing)"
  fi
}

# LanceDB memories live only in the sandbox and in the Mac's memory backups
# (scripts/chad-memory-backup.sh); chad-state does not hold them. Restores the
# newest snapshot only when the sandbox table is missing or empty.
cmd_memory_restore() {
  step "memory-restore (LanceDB from ~/.nemoclaw/backups/memory when the table is empty)"
  local out
  if out=$(CHAD_SANDBOX_MODE="$SANDBOX_MODE" CHAD_SANDBOX_CONTAINER="$SANDBOX_CONTAINER" \
    CHAD_DOCKER_HOST="$DOCKER_HOST" CHAD_K8S_NS="$K8S_NS" CHAD_POD="$POD" \
    bash "$HERE/chad-memory-backup.sh" restore-lancedb --if-empty 2>&1); then
    ok "${out##*\] }"
  else
    warn "${out##*\] } (continuing)"
  fi
}

cmd_brain_restore() {
  step "brain-restore (gbrain cold copy from ~/.nemoclaw/backups/memory when the brain is still empty)"
  local out
  if out=$(CHAD_SANDBOX_MODE="$SANDBOX_MODE" CHAD_SANDBOX_CONTAINER="$SANDBOX_CONTAINER" \
    CHAD_DOCKER_HOST="$DOCKER_HOST" CHAD_K8S_NS="$K8S_NS" CHAD_POD="$POD" \
    bash "$HERE/chad-memory-backup.sh" restore-gbrain --if-empty 2>&1); then
    ok "${out##*\] }"
  else
    bad "${out##*\] }"
  fi
}

cmd_embed_backfill() {
  step "embed-backfill (gbrain embed --stale in background; NVIDIA NIM)"
  # After a restore the imported pages have no embeddings — semantic recall is
  # dark until backfilled. The nightly gbrain-dream cron does this incrementally;
  # this kicks it now, detached, so a big restore doesn't block the terminal.
  local miss
  miss=$(sshp 'gbrain health 2>&1 | grep -i "missing embeddings" | grep -oE "[0-9]+" | head -1')
  if [ "${miss:-0}" = "0" ]; then
    ok "no missing embeddings"
    return 0
  fi
  warn "${miss} pages missing embeddings — backfilling in background"
  sshp "nohup sh -c 'gbrain embed --stale --yes > /tmp/gbrain-embed.log 2>&1' >/dev/null 2>&1 & echo started pid \$!"
  dim "progress: ssh $SSH_HOST 'tail -f /tmp/gbrain-embed.log'"
}

# Email sender lists + per-sender auto-action rules (host creds CHAD_EMAIL_SENDERS)
# → pod state file, merged into the live auto-actions.json. Keeps operator
# addresses out of the public repo (email-check, EMAIL-POLICY.md and the
# auto-actions template all read them from here).
cmd_senders_sync() {
  step "senders-sync (email senders + per-sender auto-action rules → pod, from host creds)"
  local b64 out
  b64="$(python3 -c "import json,base64;v=json.load(open('$HOST_CREDS')).get('CHAD_EMAIL_SENDERS') or {};print(base64.b64encode(json.dumps(v).encode()).decode() if v.get('admin') else '')" 2>/dev/null || true)"
  if [ -z "$b64" ]; then
    bad "no CHAD_EMAIL_SENDERS.admin in $HOST_CREDS — email-check would leave the inbox untouched"
    return 1
  fi
  local py='import json,os
sf,af=os.environ["SF"],os.environ["AF"]
s=json.load(open(sf))
if not os.path.exists(af):
    print("senders written; no auto-actions.json yet"); raise SystemExit
p=json.load(open(af)); n=0
for sec,rules in (s.get("auto_actions") or {}).items():
    tgt=p.setdefault(sec,{"_default":"block"})
    for k,v in rules.items():
        if tgt.get(k)!=v:
            tgt[k]=v; n+=1
json.dump(p,open(af+".tmp","w"),indent=2); os.replace(af+".tmp",af)
print("senders written; auto-actions rules changed:",n)'
  out="$(sshp "mkdir -p \$(dirname '$SENDERS_FILE') && echo '$b64' | base64 -d > '$SENDERS_FILE.tmp' && mv '$SENDERS_FILE.tmp' '$SENDERS_FILE' && SF='$SENDERS_FILE' AF='$AUTO_ACTIONS_FILE' python3 -c '$py'")"
  case "$out" in
    *"senders written"*) ok "$out" ;;
    *)
      bad "senders-sync failed: $(echo "$out" | tail -2)"
      return 1
      ;;
  esac
}

cmd_gate_sync() {
  step "gate-sync (push operator allowlist from host creds → pod file, restart shim)"
  cmd_senders_sync || true
  local list
  list="$(python3 -c "import json;v=json.load(open('$HOST_CREDS')).get('CHAD_OPERATOR_ALLOWLIST','');print(','.join(v) if isinstance(v,list) else v)" 2>/dev/null || true)"
  if [ -z "$list" ]; then
    bad "no CHAD_OPERATOR_ALLOWLIST in $HOST_CREDS — gate would be fail-open"
    return 1
  fi
  dim "operators: $list"
  sshp "mkdir -p \$(dirname '$ALLOWLIST_FILE'); printf '%s\n' '$list' | tr ',' '\n' > '$ALLOWLIST_FILE'; echo wrote" >/dev/null
  ok "allowlist file written"
  cmd_restart_shim
  cmd_gate_check
}

cmd_gate_check() {
  step "gate-check (Chad-lite allowlist: deny non-operator, allow operator)"
  local op deny allow
  op="$(python3 -c "import json;v=json.load(open('$HOST_CREDS')).get('CHAD_OPERATOR_ALLOWLIST','');print((v[0] if isinstance(v,list) else v.split(',')[0]).strip())" 2>/dev/null || true)"
  deny=$(sshp "curl -sS -m 20 http://127.0.0.1:$SHIM_PORT/v1/chat/completions -H 'Content-Type: application/json' -H \"Authorization: Bearer \$(cat '$SHIM_KEY_FILE' 2>/dev/null)\" -H 'X-OpenWebUI-User-Email: nobody@example.invalid' -d '{\"model\":\"chad\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}'")
  echo "$deny" | grep -q "Chad Lite" && ok "non-operator DENIED (Chad Lite)" || bad "non-operator NOT denied — gate is fail-open!"
  if [ -n "$op" ]; then
    allow=$(sshp "curl -sS -m 45 http://127.0.0.1:$SHIM_PORT/v1/chat/completions -H 'Content-Type: application/json' -H \"Authorization: Bearer \$(cat '$SHIM_KEY_FILE' 2>/dev/null)\" -H 'X-OpenWebUI-User-Email: $op' -d '{\"model\":\"chad\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}'")
    # Require a real completion: a dead shim (curl error) must not read as "allowed".
    if echo "$allow" | grep -q "Chad Lite"; then
      bad "operator $op wrongly DENIED"
    elif echo "$allow" | grep -q '"choices"'; then
      ok "operator $op passes the gate"
    else
      bad "operator check got no completion: $(echo "$allow" | head -c 120)"
    fi
  fi
}

cmd_inbox_prune() {
  step "inbox-prune (strip watchdog error noise)"
  sshp "
    cp '$INBOX' '$INBOX.bak.\$(date -u +%Y%m%dT%H%M%SZ)' 2>/dev/null
    b=\$(wc -l < '$INBOX' 2>/dev/null || echo 0)
    grep -vE '\"kind\":\"(chad-shim-restart-failed|spawn-poll-error|skill-watch-error)\"' '$INBOX' > '$INBOX.tmp' 2>/dev/null && mv '$INBOX.tmp' '$INBOX'
    a=\$(wc -l < '$INBOX' 2>/dev/null || echo 0)
    echo \"inbox: \$b -> \$a (removed \$((b-a)))\"
  "
}

# embed_verdict HTTP_CODE BODY -> "ok", or "HTTP <code>: <detail>" for a failed
# embeddings call (NVIDIA puts the reason in .detail, OpenAI in .error.message).
embed_verdict() {
  [ "$1" = 200 ] && {
    echo ok
    return 0
  }
  printf 'HTTP %s: %s\n' "${1:-none}" "$(python3 -c 'import json,sys
try: b = json.loads(sys.argv[1])
except ValueError: b = {}
e = b.get("error")
print(str(b.get("detail") or (e.get("message") if isinstance(e, dict) else e) or "no detail")[:120])' "$2" 2>/dev/null)"
  return 1
}

# memory_embed_probe -> embed_verdict for one call to memory-lancedb's own
# embedding model, made from the Mac with that provider's key, shaped as the plugin
# sends it (dimensions, and input_type=query for nemotron-3.5-embed). Without
# embeddings the plugin can neither store nor recall: on 2026-12-19..22 NVIDIA
# answered 400 "DEGRADED function cannot be invoked" and LanceDB stayed empty.
memory_embed_probe() {
  local cfg model base dims key body out
  cfg=$(sshp "python3 -c \"import json;e=json.load(open('/sandbox/.openclaw/openclaw.json')).get('plugins',{}).get('entries',{}).get('memory-lancedb',{}).get('config',{}).get('embedding') or {};print(e.get('model',''),e.get('baseUrl',''),e.get('dimensions',''))\"" 2>/dev/null)
  read -r model base dims <<<"$cfg"
  [ -n "$model" ] && [ -n "$base" ] || {
    echo "no memory-lancedb embedding config"
    return 1
  }
  local kname=NVIDIA_API_KEY
  case "$base" in *openrouter.ai*) kname=OPENROUTER_API_KEY ;; esac
  key=$(python3 -c "import json;print(json.load(open('$HOST_CREDS')).get('$kname',''))" 2>/dev/null)
  [ -n "$key" ] || {
    echo "no $kname in host creds"
    return 1
  }
  body=$(python3 -c 'import json,sys
m, d = sys.argv[1], sys.argv[2]
p = {"model": m, "input": ["doctor probe"]}
if d.isdigit(): p["dimensions"] = int(d)
if "nemotron-3.5-embed" in m: p["input_type"] = "query"
print(json.dumps(p))' "$model" "$dims")
  out=$(curl -s -m 30 -w '\n%{http_code}' -H "Authorization: Bearer $key" -H 'Content-Type: application/json' "${base%/}/embeddings" -d "$body" 2>/dev/null)
  embed_verdict "$(printf '%s\n' "$out" | tail -1)" "$(printf '%s\n' "$out" | sed '$d')"
}

cmd_doctor() {
  step "doctor — Chad health (read-only)"
  # shim
  local code
  if [ "$SANDBOX_MODE" = container ]; then
    # Host :8901 is the LIVE pod's tunnel; probe the shim inside this container.
    code=$(sshp "curl -sS -o /dev/null -w '%{http_code}' -m 6 http://127.0.0.1:$SHIM_PORT/v1/models 2>/dev/null")
  else
    code=$(curl -sS -o /dev/null -w '%{http_code}' -m 6 "http://127.0.0.1:$SHIM_PORT/v1/models" 2>/dev/null)
  fi
  [ "$code" = "200" ] && ok "shim :$SHIM_PORT → 200" || bad "shim :$SHIM_PORT → ${code:-unreachable}"
  if [ "$SANDBOX_MODE" = pod ]; then
    # 2026-10-19: `nemoclaw <container-sandbox> …` auto-started a native
    # openshell-gateway on 127.0.0.1:8080, shadowing the cluster's *:8080 →
    # every host→pod call failed "invalid peer certificate: BadSignature".
    local shadow
    shadow=$(lsof -nP -iTCP:8080 -sTCP:LISTEN 2>/dev/null | awk 'NR>1 && $1 ~ /^openshell/ {print $2}' | head -1)
    [ -n "$shadow" ] && bad "native openshell-gateway (pid $shadow) shadows the cluster on 127.0.0.1:8080 — kill it (BadSignature)"
  fi
  # sandbox reachable? sshp folds transport errors into stdout, so every check
  # below would read "sandbox not found"/BadSignature text as a value — stop here.
  if [ "$(sshp 'echo chad-reachable')" != chad-reachable ]; then
    bad "sandbox unreachable via $([ "$SANDBOX_MODE" = container ] && echo "openshell sandbox exec" || echo "ssh $SSH_HOST") — check gateway on :8080, CLI mTLS, handshake secret"
    return 1
  fi
  # gateway
  # Container gateways bind a 1879x dashboard port (18791 on chad-next), not 18789.
  local gwp="$GW_PORT"
  [ "$SANDBOX_MODE" = container ] && gwp='1879[0-9]'
  [ "$(sshp "ss -tln 2>/dev/null | grep -qE ':$gwp' && echo y")" = "y" ] && ok "gateway listening :$gwp" || bad "gateway not listening :$gwp"
  local itmo
  # shellcheck disable=SC2046
  itmo=$($(inference_gw_args) inference get 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | awk '/Gateway inference/{g=1} g && /Timeout:/{print $2; exit}' | tr -dc '0-9')
  [ "${itmo:-0}" -ge "$INFERENCE_TIMEOUT" ] && ok "inference timeout ${itmo}s" || warn "inference timeout ${itmo:-?}s < ${INFERENCE_TIMEOUT}s — long replies 503 (run: chad-ops inference-timeout)"
  # A real completion through the sandbox route. NVIDIA withdrew the configured
  # model on ~2026-10-20 (404 "Function … Not found for account"): every reply and
  # cron failed for 4 days while the shim check above stayed green.
  local inf
  inf=$(sshp 'curl -s -m 120 https://inference.local/v1/chat/completions -H "content-type: application/json" -d "{\"model\":\"x\",\"messages\":[{\"role\":\"user\",\"content\":\"Reply with the word ok.\"}],\"max_tokens\":4000}" -o /tmp/doctor-inf.json -w "%{http_code}"; grep -o "\"detail\":\"[^\"]\{0,80\}" /tmp/doctor-inf.json')
  case "$inf" in
    200*) ok "inference answers (model route OK)" ;;
    *) bad "inference failing: HTTP ${inf} — model withdrawn? (openshell inference get; list: https://inference.local/v1/models)" ;;
  esac
  # gbrain
  local gh
  # Health score alone passes an EMPTY brain (8/10 with 0 pages, 2026-10-14) —
  # gate on page count + embed coverage too.
  local gpages gcov
  gh=$(sshp 'gbrain health 2>&1 | grep -i "health score" | head -1')
  gpages=$(sshp 'gbrain stats 2>&1 | sed -n "s/^Pages: *//p" | head -1')
  gcov=$(sshp 'gbrain health 2>&1 | sed -n "s/^Embed coverage: *\([0-9.]*\)%.*/\1/p" | head -1')
  if [ -z "$gh" ]; then
    bad "gbrain not answering (gbrain-bin missing? PGLite lock held?)"
  elif ! [[ "$gpages" =~ ^[0-9]+$ ]] || [ "$gpages" -eq 0 ]; then
    bad "gbrain EMPTY (${gpages:-?} pages) — restore brain/ from chad-state"
  elif [ "${gcov%.*}" -lt 90 ] 2>/dev/null; then
    warn "gbrain: $gpages pages, embed coverage ${gcov}% — semantic recall degraded (run: chad-ops gbrain-dims, then embed-backfill)"
  else
    ok "gbrain: $gh · $gpages pages · ${gcov}% embedded"
  fi
  # nightly workspace → brain sync: it failed for 8 of 9 pages from 2026-11-25
  # to 2026-12-19 and only the memory journal said so. Last run, today or yesterday.
  local nsync
  # shellcheck disable=SC2016 # expands in the sandbox
  nsync=$(sshp 'cd /sandbox/.openclaw/workspace/memory 2>/dev/null && for d in "$(date -u +%F)" "$(date -u -d yesterday +%F)"; do grep -q "^## Brain maintenance" "$d.md" 2>/dev/null || continue; awk "/^## Brain maintenance/{n=0} /^  FAILED: /{n++} END{print \"failed=\" n+0}" "$d.md"; break; done')
  case "$nsync" in
    *failed=0*) ok "nightly brain sync: last run wrote every page" ;;
    *failed=*) bad "nightly brain sync: ${nsync##*failed=} page(s) not written in the last run (chad-gbrain-dream)" ;;
    *) warn "nightly brain sync: no run today or yesterday (gbrain-dream cron)" ;;
  esac
  # long-term memory backups (scripts/chad-memory-backup.sh)
  local mb
  if mb=$(bash "$HERE/chad-memory-backup.sh" status 2>&1); then
    ok "memory backups: $(printf '%s' "$mb" | head -2 | tr '\n' ';' | sed 's/;$//')"
  else
    warn "memory backups overdue: $(printf '%s' "$mb" | head -2 | tr '\n' ';' | sed 's/;$//') (launchd dev.nemoclaw.chad-memory-backup)"
  fi
  # A fresh backup of an empty store is still no memory: say why it is empty.
  if printf '%s' "$mb" | grep -q 'EMPTY (0 memories)'; then
    local emb
    emb=$(memory_embed_probe)
    if [ "$emb" = ok ]; then
      warn "LanceDB holds 0 memories but its embedding model answers — capture is not storing (gateway log: memory-lancedb)"
    else
      bad "LanceDB holds 0 memories: its embedding model fails ($emb) — no capture or recall until it answers or the model is switched"
    fi
  fi
  # startup workspace files: a wipe or onboard can leave OpenClaw's stock templates (scripts/chad-memory-audit.sh)
  local tmpl
  tmpl=$(bash "$HERE/chad-memory-audit.sh" bootstrap 2>/dev/null | grep 'STOCK TEMPLATE' | sed -E 's/.*bootstrap: ([A-Z]+\.md).*/\1/' | tr '\n' ' ')
  if [ -n "$tmpl" ]; then
    warn "workspace files still OpenClaw's stock templates: $tmpl(chad-ops memory-audit)"
  else
    ok "workspace persona files filled in"
  fi
  # binaries
  local drift
  drift=$( (cd "$HERE" && ./chad-deploy.sh --verify 2>/dev/null | grep -oE 'drift=[0-9]+  absent=[0-9]+'))
  echo "$drift" | grep -q 'drift=0  absent=0' && ok "binaries in sync ($drift)" || warn "binary drift: ${drift:-unknown} — run: chad-ops deploy"
  # allowlist gate
  local n
  n=$(sshp "test -s '$ALLOWLIST_FILE' && wc -l < '$ALLOWLIST_FILE'")
  [[ "$n" =~ ^[0-9]+$ ]] && ok "allowlist gate armed ($n operators)" || bad "allowlist EMPTY — gate fail-open (run: chad-ops gate-sync)"
  # crons registered (canonical durable set = 9 pod crons; workspace-backup, spawn-poll, skill-watch are host timers)
  local crons
  crons=$(sshp "openclaw cron list 2>/dev/null | grep -cE 'cron [0-9*]'")
  [[ "$crons" =~ ^[0-9]+$ ]] || crons=0
  [ "$crons" -ge "$POD_CRONS" ] && ok "crons registered ($crons)" || warn "only ${crons:-0} crons registered (expect $POD_CRONS) — run: chad-ops cron-reload"
  # proton-tool wrapper (email-check cron + proton-calendar skill)
  if kx 'head -c2 /usr/local/bin/proton-tool' | grep -q '^#!'; then ok "proton-tool wrapper installed"; else bad "proton-tool is the raw binary — email/calendar broken (run: chad-ops proton-wrap)"; fi
  # The pre-2026-10-14 build hard-codes web-mail@5.0.36, which Proton rejects (422
  # "out of date"). proton-wrap swaps in the cached current build, which works
  # only before the first Proton call in a fresh container: OpenShell pins each
  # egress binary's hash on first use, and a later swap is denied ("binary
  # integrity check failed", seen 2026-12-17). Once the old build is pinned,
  # only a container restart clears it. No login here: SRP logins are
  # rate-limited and can trigger a CAPTCHA.
  if kx 'grep -a -c PROTON_APP_VERSION /usr/local/bin/proton-tool-bin' | grep -q '^[1-9]'; then ok "proton-tool-bin is a current build"; else bad "proton-tool-bin is the retired web-mail@5.0.36 build — Proton rejects it, email/calendar down (run: chad-ops proton-wrap)"; fi
  # Last email sweep, from chad-mail-check's status file (the cron run itself
  # reads "ok" even when Proton failed).
  local es
  es=$(kx 'cat /sandbox/.openclaw/workspace/state/email-status.json 2>/dev/null' | python3 -c '
import json, sys
try:
    s = json.load(sys.stdin)
except Exception:
    print("none"); sys.exit()
print(("ok " if s.get("ok") else "fail ") + s.get("ts", "?") + " " + (s.get("reason") or ""))' 2>/dev/null)
  case "$es" in
    ok\ *) ok "email sweep OK (last ${es#ok })" ;;
    fail\ *) bad "email sweep failing: ${es#fail }" ;;
    *) warn "no email sweep recorded yet (email-check cron)" ;;
  esac
  # gh auth (github/gh-issues skills shell out to gh)
  local ghw
  ghw=$(sshp 'env -u GH_TOKEN -u GITHUB_TOKEN gh api user --jq .login 2>/dev/null')
  [[ "$ghw" =~ ^[A-Za-z0-9-]+$ ]] && ok "gh authenticated ($ghw)" || bad "gh not authenticated (run: chad-ops gh-auth)"
  # Chad's custom skills loaded (extraDirs)
  local sk
  sk=$(sshp "python3 -c \"import json;print('y' if 'openclaw-data/skills' in str(json.load(open('/sandbox/.openclaw/openclaw.json')).get('skills',{}).get('load',{}).get('extraDirs')) else 'n')\"")
  [ "$sk" = "y" ] && ok "custom skills loaded (extraDirs set)" || bad "skills.load.extraDirs unset — Chad skills dark (run: chad-ops skills-register)"
  # chad-webui MCP server registered (webui__* tools)
  local mc
  mc=$(sshp "python3 -c \"import json;print('y' if 'chad-webui-mcp' in str(json.load(open('/sandbox/.openclaw/openclaw.json')).get('mcp',{}).get('servers',{}).get('webui',{})) else 'n')\"")
  [ "$mc" = "y" ] && ok "webui MCP server registered" || bad "webui MCP unregistered — Chad has no OpenWebUI tools (run: chad-ops mcp-register)"
  local ml
  ml=$(sshp 'python3 -c "import json;p=json.load(open(\"/sandbox/.openclaw/openclaw.json\")).get(\"plugins\",{});print(\"y\" if (p.get(\"slots\") or {}).get(\"memory\")==\"memory-lancedb\" and p.get(\"entries\",{}).get(\"memory-lancedb\",{}).get(\"enabled\") else \"n\")"' 2>/dev/null)
  [ "$ml" = "y" ] && ok "memory-lancedb in memory slot (auto-recall)" || bad "memory-lancedb off — no long-term recall (run: chad-ops memory-register)"
  if [ "$ml" = y ] && [ "$SANDBOX_MODE" != container ]; then
    [ "$(kx "grep -c 'nemoclaw: operator-aware memory' /usr/local/lib/node_modules/openclaw/dist/extensions/memory-lancedb/index.js")" = 1 ] \
      && ok "memory capture patch in place" || bad "memory capture patch missing — chats are not saved (run: chad-ops memory-register, then restart-gateway)"
  fi
  # gbrain embed config (OpenRouter key in the pod, model not clobbered)
  local ek
  ek=$(sshp "python3 -c \"import json;c=json.load(open('/sandbox/.gbrain/config.json'));k=json.load(open('/sandbox/.nemoclaw/credentials.json')).get('OPENROUTER_API_KEY','');print('y' if k and str(c.get('embedding_model','')) == '$GBRAIN_EMBED_MODEL' else 'n')\"" 2>/dev/null)
  [ "$ek" = "y" ] && ok "gbrain embed config OK ($GBRAIN_EMBED_MODEL)" || bad "gbrain embed model/key wrong → embeds fail (run: chad-ops creds-sync, then chad-ops gbrain-config)"
  # inbox noise today
  local errs
  errs=$(sshp "grep \$(date -u +%Y-%m-%d) '$INBOX' 2>/dev/null | grep -c '\"severity\":\"error\"'")
  [[ "$errs" =~ ^[0-9]+$ ]] || errs=0
  [ "$errs" -gt 50 ] && warn "agent-inbox has ${errs} error events today (run: chad-ops inbox-prune)" || ok "agent-inbox clean (${errs:-0} errors today)"
  # chad-state backup freshness (host launchd dev.nemoclaw.chad-backup runs every 6h)
  local tok repo last
  tok=$(python3 -c "import json;print(json.load(open('$HOST_CREDS')).get('GITHUB_TOKEN',''))" 2>/dev/null)
  repo=$(python3 -c "import json;print(json.load(open('$HOST_CREDS')).get('CHAD_STATE_REPO','tantodefi/chad-state'))" 2>/dev/null)
  last=$(curl -fsS -m 15 -H "Authorization: token $tok" "https://api.github.com/repos/$repo/commits?per_page=1" 2>/dev/null \
    | python3 -c "import json,sys,datetime as d;c=json.load(sys.stdin)[0]['commit']['committer']['date'];print(int((d.datetime.now(d.timezone.utc)-d.datetime.fromisoformat(c.replace('Z','+00:00'))).total_seconds()//3600))" 2>/dev/null)
  if ! [[ "$last" =~ ^[0-9]+$ ]]; then
    warn "chad-state backup age unknown (GitHub API unreachable or token lacks access)"
  elif [ "$last" -gt 12 ]; then
    warn "last chad-state backup ${last}h ago (expect ≤6h) — host job dev.nemoclaw.chad-backup not running? see ~/.nemoclaw/openwebui/chad-backup.log"
  else
    ok "chad-state backup fresh (${last}h ago)"
  fi
}

nemoclaw_for_sandbox() { # NemoClaw CLI aimed at this sandbox's gateway
  if [ "$SANDBOX_MODE" = container ]; then
    # Without these the CLI auto-starts a native gateway on 127.0.0.1:8080 that
    # shadows the live pod cluster (BadSignature on every host→pod call).
    NEMOCLAW_GATEWAY_PORT="${CHAD_GATEWAY_PORT:-8088}" NEMOCLAW_OPENSHELL_BIN="$OPENSHELL_BIN" nemoclaw "$SANDBOX_NAME" "$@"
  else
    nemoclaw "$SANDBOX_NAME" "$@"
  fi
}

# Container-mode rehearsal while live Chad still runs on the pod cluster.
rehearsal_with_live_pod() {
  [ "$SANDBOX_MODE" = container ] && docker ps --format '{{.Names}}' | grep -qx openshell-cluster-nemoclaw
}

cmd_policy_sync() {
  step "policy-sync (apply the presets in chad-policy-presets.txt that are missing)"
  # A freshly onboarded sandbox has ~5 presets vs chad's 25, so restore's git
  # clone, gh and chad-webui all hit 403s (2026-10-19 rehearsal).
  local want have p n=0 fail=0
  if rehearsal_with_live_pod; then
    # NemoClaw policy writes for a container sandbox auto-start a native gateway
    # on 127.0.0.1:8080, which takes the live pod offline (2026-10-19, twice).
    # Safe only once the pod cluster is stopped (cutover step).
    bad "policy-sync refused: pod cluster still running (would shadow :8080) — run after the cutover stops it"
    return 1
  fi
  want=$(grep -vE '^\s*(#|$)' "$HERE/chad-policy-presets.txt")
  have=$(nemoclaw_for_sandbox policy-list 2>&1 | sed -E 's/\x1b\[[0-9;]*m//g')
  if echo "$have" | grep -q "Could not query OpenShell"; then
    bad "policy state unavailable (gateway unreachable) — skipped"
    return 1
  fi
  have=$(echo "$have" | grep "●" | awk '{print $2}')
  for p in $want; do
    echo "$have" | grep -qx "$p" && continue
    if nemoclaw_for_sandbox policy-add "$p" --yes >/dev/null 2>&1; then n=$((n + 1)); else
      fail=$((fail + 1))
      warn "policy-add $p failed"
    fi
  done
  [ "$fail" -eq 0 ] && ok "presets in sync ($n added)" || bad "$fail presets failed to apply ($n added)"
}

INFERENCE_TIMEOUT="${CHAD_INFERENCE_TIMEOUT:-300}"

inference_gw_args() { # the CLI that owns this sandbox's gateway
  if [ "$SANDBOX_MODE" = container ]; then echo "$OPENSHELL_BIN -g $GW_NAME"; else echo "openshell"; fi
}

cmd_inference_timeout() {
  step "inference-timeout (gateway inference route timeout ≥ ${INFERENCE_TIMEOUT}s)"
  # The route defaults to 60s. Nemotron reasons for ~60s on long prompts, so
  # anything longer came back as HTTP 503 — the distiller and Chad's own long
  # replies (2026-10-19). Onboard re-creates the route at the default.
  local cur
  # shellcheck disable=SC2046
  cur=$($(inference_gw_args) inference get 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | awk '/Gateway inference/{g=1} g && /Timeout:/{print $2; exit}' | tr -dc '0-9')
  if [ -n "$cur" ] && [ "$cur" -ge "$INFERENCE_TIMEOUT" ]; then
    ok "timeout ${cur}s"
    return 0
  fi
  # shellcheck disable=SC2046
  if $(inference_gw_args) inference update --timeout "$INFERENCE_TIMEOUT" >/dev/null 2>&1; then
    ok "timeout ${cur:-?}s → ${INFERENCE_TIMEOUT}s"
  else
    bad "could not set inference timeout (was ${cur:-?}s)"
  fi
}

RUNTIME_CACHE="${CHAD_RUNTIME_CACHE:-$HOME/.nemoclaw/cache/runtime-bins}"

# Copy a host file into the sandbox at $2 (binary-safe; works in pod + container mode).
put_into_sandbox() {
  if [ "$SANDBOX_MODE" = container ]; then
    docker cp "$1" "$SANDBOX_CONTAINER:$2"
  else
    docker exec -i "$DOCKER_HOST" kubectl exec -i -n "$K8S_NS" "$POD" -- sh -c "cat > '$2'" <"$1"
  fi
}

# gbrain/bun pins (version, bun sha256s): scripts/gbrain-patches/runtime.lock,
# also read by gbrain-patches/build-runtime.sh, which builds the cache files.
# shellcheck source=gbrain-patches/runtime.lock
. "$HERE/gbrain-patches/runtime.lock"
GBRAIN_RUNTIME_VERSION="$GBRAIN_VERSION"

# cached_ok FILE SHA256 — the cached file exists and matches its pin. A stale or
# hand-swapped binary must not reach the sandbox: OpenShell then pins the wrong
# hash for that path until the sandbox is recreated.
cached_ok() {
  [ -f "$1" ] || return 1
  [ "$(shasum -a 256 "$1" | awk '{print $1}')" = "$2" ] && return 0
  bad "$(basename "$1") in $RUNTIME_CACHE does not match runtime.lock — rebuild with gbrain-patches/build-runtime.sh"
  return 1
}

cmd_runtime_bins() {
  step "runtime-bins (gh, proton-tool-bin, bun, gbrain ${GBRAIN_RUNTIME_VERSION} lib + gbrain-bin)"
  # The 0.0.116 container image has none of these, and a container recreated by
  # onboard starts without them (2026-10-19 rehearsal). The pod image bakes
  # gh/proton/bun but only gbrain 0.14 — and a recreated pod reverts
  # /usr/local to the image — so the gbrain check below runs in BOTH modes.
  # Static aarch64 binaries cached in $RUNTIME_CACHE (see scripts/gbrain-patches/README.md).
  local b n=0
  if [ "$SANDBOX_MODE" = container ]; then
    for b in gh proton-tool-bin bun; do
      if kx "test -x /usr/local/bin/$b && echo y" | grep -q y; then continue; fi
      [ -x "$RUNTIME_CACHE/$b" ] || {
        bad "$b missing in container and not cached in $RUNTIME_CACHE"
        continue
      }
      # shellcheck disable=SC2154 # set by runtime.lock
      if [ "$b" = bun ]; then cached_ok "$RUNTIME_CACHE/bun" "$BUN_SHA256_aarch64" || continue; fi
      # kx returns grep's status (1 on empty output), so don't chain on it.
      put_into_sandbox "$RUNTIME_CACHE/$b" "/usr/local/bin/$b" && {
        kx "chown 0:0 /usr/local/bin/$b && chmod 755 /usr/local/bin/$b" >/dev/null # docker cp keeps the host uid
        n=$((n + 1))
      }
    done
  fi
  # gbrain lib: must be exactly GBRAIN_RUNTIME_VERSION (a 0.14 lib can't read a 0.60 brain).
  if ! kx "grep -q '\"version\": *\"$GBRAIN_RUNTIME_VERSION\"' /usr/local/lib/gbrain/node_modules/gbrain/package.json && echo y" | grep -q y; then
    if [ -f "$RUNTIME_CACHE/gbrain-lib.tgz.sha256" ] \
      && ! (cd "$RUNTIME_CACHE" && shasum -a 256 -c gbrain-lib.tgz.sha256 >/dev/null 2>&1); then
      bad "gbrain-lib.tgz in $RUNTIME_CACHE does not match its .sha256 — rebuild with gbrain-patches/build-runtime.sh"
    elif [ -f "$RUNTIME_CACHE/gbrain-lib.tgz" ]; then
      # --no-same-owner: extracted as root, so the library stays root-owned even
      # from an older tarball packed with the builder's uid.
      put_into_sandbox "$RUNTIME_CACHE/gbrain-lib.tgz" /tmp/gbrain-lib.tgz && {
        kx 'mkdir -p /usr/local/lib && rm -rf /usr/local/lib/gbrain && tar xzf /tmp/gbrain-lib.tgz --no-same-owner -C /usr/local/lib && rm -f /tmp/gbrain-lib.tgz' >/dev/null
        n=$((n + 1))
      }
    else
      bad "gbrain lib not $GBRAIN_RUNTIME_VERSION and $RUNTIME_CACHE/gbrain-lib.tgz not cached"
    fi
  fi
  # gbrain-bin: bun >= 1.4.4 installed AS gbrain-bin, never over /usr/local/bin/bun
  # (OpenShell pins each egress binary's sha256 on first use; replacing bun in
  # place gets every bun-using preset denied: "Binary integrity violation").
  # gbrain-wrapper.sh execs it with cli.ts.
  if kx 'head -c 2 /usr/local/bin/gbrain-bin 2>/dev/null' | grep -q '^#!' \
    || ! kx 'test -x /usr/local/bin/gbrain-bin && echo y' | grep -q y; then
    # shellcheck disable=SC2154 # set by runtime.lock
    if [ -x "$RUNTIME_CACHE/gbrain-bin" ] && cached_ok "$RUNTIME_CACHE/gbrain-bin" "$GBRAIN_BUN_SHA256_aarch64"; then
      put_into_sandbox "$RUNTIME_CACHE/gbrain-bin" /tmp/gbrain-bin && {
        kx 'install -m 755 /tmp/gbrain-bin /usr/local/bin/gbrain-bin && rm -f /tmp/gbrain-bin' >/dev/null
        n=$((n + 1))
      }
    else
      bad "gbrain-bin (bun >= 1.4.4) not usable from $RUNTIME_CACHE"
    fi
  fi
  ok "runtime bins present ($n installed)"
}

RECOVERED_MARK=/sandbox/.openclaw-data/state/.chad-recovered

cmd_autorecover() {
  # launchd every 10 min. The 2026-10-19 OOM restart wiped the writable layer
  # and Chad sat broken for ~13h because nothing ran `recover`. The marker lives
  # on that same ephemeral layer, so "marker missing" == "wiped, not recovered".
  local lock="${TMPDIR:-/tmp}/chad-autorecover.lock" last="$HOME/.nemoclaw/state/autorecover-last" r
  find "$lock" -maxdepth 0 -mmin +120 -exec rmdir {} \; 2>/dev/null # stale lock
  mkdir "$lock" 2>/dev/null || return 0
  trap 'rmdir "'"$lock"'" 2>/dev/null' RETURN
  r=$(sshp "test -f $RECOVERED_MARK && echo present || echo missing")
  if [ "$SANDBOX_MODE" = pod ] && ! echo "$r" | grep -qE 'present|missing'; then
    # Unreachable. Heal the two causes seen on 2026-10-19, then re-probe:
    # a native gateway shadowing 127.0.0.1:8080 (BadSignature), and the ssh
    # handshake secret rotating when openshell-0 is recreated (rc 255).
    local shadow
    shadow=$(lsof -nP -iTCP:8080 -sTCP:LISTEN 2>/dev/null | awk 'NR>1 && $1 ~ /^openshell/ {print $2}' | head -1)
    if [ -n "$shadow" ]; then
      warn "autorecover: killing native gateway $shadow shadowing :8080"
      kill "$shadow" 2>/dev/null
      sleep 3
    fi
    if "$OPENSHELL_LEGACY_BIN" sandbox list 2>/dev/null | grep -q "$SANDBOX_NAME.*Ready"; then
      sshp 'echo ok' | grep -q '^ok$' || cmd_handshake_sync
    fi
    r=$(sshp "test -f $RECOVERED_MARK && echo present || echo missing")
  fi
  case "$r" in
    *present*) return 0 ;;
    *missing*) ;;
    *) # still unreachable (cluster/gateway down): recover can't help yet
      warn "autorecover: $(date -u +%FT%TZ) sandbox unreachable over ssh (openshell CLI: $("$OPENSHELL_LEGACY_BIN" --version 2>&1 | head -1), needs 0.0.36)"
      return 0
      ;;
  esac
  # Back off: a recover that leaves the marker unwritten must not bounce the
  # gateway/shim every 10 minutes.
  if [ -f "$last" ] && [ -n "$(find "$last" -mmin -60 2>/dev/null)" ]; then
    warn "autorecover: wipe detected, last attempt <60 min ago — waiting"
    return 0
  fi
  mkdir -p "$(dirname "$last")" && date -u +%FT%TZ >"$last"
  step "autorecover: sandbox wiped (no $RECOVERED_MARK) — running recover $(date -u +%FT%TZ)"
  # Watchdog: launchd starts no new run while this one lives, so a hung step
  # (2026-12-16: 16 h in mark_recovered) stalls autorecover for good. Past
  # the limit, end this run's process group; the next tick retries. Only when
  # this script leads its own group (launchd), never an interactive shell's.
  local wd=""
  if [ "$(ps -o pgid= -p $$ | tr -d ' ')" = "$$" ]; then
    (
      trap 'kill "$s" 2>/dev/null; exit 0' TERM
      sleep "${CHAD_AUTORECOVER_MAX_SECS:-5400}" &
      s=$!
      wait "$s" || exit 0
      echo "autorecover: recover exceeded ${CHAD_AUTORECOVER_MAX_SECS:-5400}s — stopping it" >&2
      rmdir "$lock" 2>/dev/null
      kill -TERM -- "-$$"
    ) &
    wd=$!
  fi
  cmd_recover
  [ -n "$wd" ] && kill "$wd" 2>/dev/null
  return 0
}

mark_recovered() {
  # Only after the essentials are back, so autorecover retries a partial recover.
  local crons pages
  # Bounded in the sandbox: on 2026-12-16 an unbounded `gbrain stats` here hung
  # for 16 h, holding the autorecover lock so no later run could start.
  crons=$(sshp 'timeout 120 openclaw cron list --json 2>/dev/null' | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin); print(len(d.get("jobs", d) if isinstance(d, dict) else d))
except Exception: print(0)' 2>/dev/null)
  pages=$(sshp 'timeout 180 gbrain stats 2>/dev/null' | awk '/^Pages:/{print $2}')
  if [ "${crons:-0}" -ge "$POD_CRONS" ] && [ "${pages:-0}" -gt 0 ]; then
    sshp "mkdir -p \$(dirname $RECOVERED_MARK) && date -u +%FT%TZ > $RECOVERED_MARK" >/dev/null
    ok "recovered marker written (crons=$crons pages=$pages)"
  else
    warn "not marking recovered (crons=${crons:-0} pages=${pages:-0}) — autorecover will retry"
  fi
}

cmd_recover() {
  step "RECOVER — full post-restart cold-start (idempotent; skips healthy steps)"
  # Order matters:
  #  - creds-sync before restore (restore needs GITHUB_TOKEN on the pod).
  #  - chown + gbrain-fix before restore (so it runs as sandbox and imports).
  #  - deploy AFTER restore: restore repopulates bin/ from the backup, which can
  #    be stale or non-executable (mode 644 → rc=126). deploy is the authoritative
  #    source for binaries/config, so it must win — run it last of the two.
  #  - restart gateway/shim after deploy+chown so they pick up fresh binaries.
  cmd_creds_sync
  cmd_runtime_bins # gbrain 0.60 lib + gbrain-bin (both modes); gh/proton/bun (container)
  cmd_policy_sync  # egress presets before anything that needs GitHub/OpenWebUI
  cmd_inference_timeout
  cmd_gh_auth
  cmd_chown
  cmd_gbrain_fix
  cmd_proton_wrap
  cmd_gbrain_config # report NVIDIA embed model + key presence (0.60 no longer clobbers)
  # Deploy once BEFORE restore too: restore runs chad-restore-from-github, which
  # a fresh container image does not have (rehearsal 2026-10-19: "not found").
  # The deploy after restore still wins over stale restored bin/.
  [ "$SANDBOX_MODE" = container ] && { cmd_deploy || true; }
  cmd_restore_data
  cmd_brain_restore   # only if the chad-state import left the brain empty
  cmd_restore_runtime # small config files restore-data skips when the brain survived
  # No gbrain-dims here: the current embedder (OpenRouter text-embedding-3-small)
  # uses 1536, and forcing vector(2048) would break it.
  cmd_deploy || true
  cmd_bonjour_off     # before gateway restart: stops the ~20s crash loop
  cmd_skills_register # before gateway restart: loads Chad's custom skills
  cmd_skills_trim     # before gateway restart: unused bundled skills/plugins off
  cmd_mcp_register    # before gateway restart: loads the webui__* MCP tools
  cmd_memory_restore  # before register and restart: LanceDB is not in chad-state
  cmd_memory_register # before gateway restart: lancedb auto-recall/capture
  cmd_restart_gateway
  # AFTER the restart: `cron add` talks to the gateway; on a cold start it is
  # down until here, so every add failed (2026-10-19: errors=10, 0 crons).
  cmd_cron_reload # reconcile gateway ← jobs.json (restores the durable cron set)
  cmd_gate_sync   # writes allowlist, restarts shim, verifies deny/allow
  cmd_chat_prune  # before backfill: don't embed pages we're about to delete
  # Mark BEFORE the backfill: it holds PGLite's lock, so `gbrain stats` reads 0
  # pages and the marker was never written (2026-10-19, second wipe).
  mark_recovered
  cmd_embed_backfill
  echo
  step "post-recovery doctor"
  cmd_doctor
}

usage() { sed -n '4,45p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

main() {
  local c="${1:-}"
  shift || true
  case "$c" in
    doctor) cmd_doctor ;;
    recover) cmd_recover ;;
    autorecover) cmd_autorecover ;;
    runtime-bins) cmd_runtime_bins ;;
    policy-sync) cmd_policy_sync ;;
    inference-timeout) cmd_inference_timeout ;;
    mark-recovered) mark_recovered ;;
    deploy) cmd_deploy "$@" ;;
    verify) cmd_verify ;;
    chown) cmd_chown ;;
    gbrain-fix) cmd_gbrain_fix ;;
    restart-shim) cmd_restart_shim ;;
    restart-gateway) cmd_restart_gateway ;;
    skills-trim) cmd_skills_trim ;;
    creds-sync) cmd_creds_sync ;;
    gh-auth) cmd_gh_auth ;;
    proton-wrap) cmd_proton_wrap ;;
    handshake-sync) cmd_handshake_sync ;;
    cli-mtls) cmd_cli_mtls ;;
    gbrain-dims) cmd_gbrain_dims ;;
    restore-data) cmd_restore_data ;;
    cron-reload) cmd_cron_reload ;;
    restore-runtime) cmd_restore_runtime ;;
    embed-backfill) cmd_embed_backfill ;;
    chat-prune) cmd_chat_prune ;;
    memory-register) cmd_memory_register ;;
    memory-restore) cmd_memory_restore ;;
    brain-restore) cmd_brain_restore ;;
    memory-audit) bash "$HERE/chad-memory-audit.sh" "$@" ;;
    bonjour-off) cmd_bonjour_off ;;
    gbrain-config) cmd_gbrain_config ;;
    skills-register) cmd_skills_register ;;
    mcp-register) cmd_mcp_register ;;
    gate-sync) cmd_gate_sync ;;
    senders-sync) cmd_senders_sync ;;
    gate-check) cmd_gate_check ;;
    inbox-prune) cmd_inbox_prune ;;
    "" | -h | --help) usage ;;
    *)
      echo "chad-ops: unknown command '$c'" >&2
      usage
      exit 2
      ;;
  esac
}
main "$@"
