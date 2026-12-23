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

# Container mode, the registration script itself: run it against a fake
# /sandbox tree and a fake `openclaw` that records what it was asked to set.
KX=patched INSTALLED=y
sb="$tmp/sb"
mkdir -p "$sb/.nemoclaw" "$sb/.openclaw" "$tmp/bin"
cat >"$tmp/bin/openclaw" <<'SH'
#!/bin/sh
printf '%s\t%s\n' "$3" "$4" >>"$OPENCLAW_LOG"
[ -z "$OPENCLAW_FAIL" ]
SH
chmod +x "$tmp/bin/openclaw"
export OPENCLAW_LOG="$tmp/openclaw.log" OPENCLAW_FAIL=""
sshp() { PATH="$tmp/bin:$PATH" sh -c "$(printf '%s' "$1" | sed "s#/sandbox/#$sb/#g")"; }
setv() { python3 -c 'import json,sys
for l in open(sys.argv[1]):
    k, v = l.rstrip("\n").split("\t", 1)
    if k == sys.argv[2]:
        v = json.loads(v); e = v.get("config", {}).get("embedding", {}) if isinstance(v, dict) else {}
        print(e.get(sys.argv[3], "") if sys.argv[3] != "-" else v)' "$OPENCLAW_LOG" "$1" "$2"; }
echo '{"models":{"providers":{"inference":{"apiKey":"nvapi-stand-in"}}}}' >"$sb/.openclaw/openclaw.json"
echo '{"OPENROUTER_API_KEY":"sk-or-test","NVIDIA_API_KEY":"nvapi-real"}' >"$sb/.nemoclaw/credentials.json"
: >"$OPENCLAW_LOG"
check "container: registers with OpenRouter" "$(cmd_memory_register)" ok
E=plugins.entries.memory-lancedb
check "container: model is text-embedding-3-small" "$(setv $E model)" "$MEMORY_EMBED_MODEL"
check "container: model matches pod mode" "$MEMORY_EMBED_MODEL" openai/text-embedding-3-small
check "container: base URL is OpenRouter" "$(setv $E baseUrl)" https://openrouter.ai/api/v1
check "container: 1536 dimensions" "$(setv $E dimensions)" 1536
check "container: key is the OpenRouter key, not the NVIDIA stand-in" "$(setv $E apiKey)" sk-or-test
check "container: data stays under /sandbox/.openclaw" \
  "$(python3 -c 'import json,sys
for l in open(sys.argv[1]):
    k, v = l.rstrip("\n").split("\t", 1)
    if k == "plugins.entries.memory-lancedb": print(json.loads(v)["config"]["dbPath"])' "$OPENCLAW_LOG")" "$sb/.openclaw/memory/lancedb"
check "container: plugin loaded by path" "$(grep -c "^plugins.load.paths.*$MEMORY_PLUGIN_PKG" "$OPENCLAW_LOG")" 1
check "container: memory slot set" "$(setv plugins.slots.memory -)" memory-lancedb
check "container: the key is not on the host command line" "$(grep -c sk-or-test <<<"$(declare -f memory_register_container)")" 0

# Already registered with exactly this config: nothing is set.
python3 - "$sb" "$MEMORY_PLUGIN_PKG" <<'PY'
import json, sys
sb, pkg = sys.argv[1:3]
c = {"plugins": {"load": {"paths": [pkg]}, "slots": {"memory": "memory-lancedb"}, "entries": {"memory-lancedb": {
    "enabled": True, "hooks": {"allowConversationAccess": True}, "config": {
        "embedding": {"apiKey": "sk-or-test", "model": "openai/text-embedding-3-small",
                      "baseUrl": "https://openrouter.ai/api/v1", "dimensions": 1536},
        "dbPath": sb + "/.openclaw/memory/lancedb", "autoCapture": True, "autoRecall": True}}}}}
json.dump(c, open(sb + "/.openclaw/openclaw.json", "w"))
PY
: >"$OPENCLAW_LOG"
check "container: an OpenRouter registration is left alone" "$(cmd_memory_register)" ok
check "container: nothing set when already registered" "$(wc -l <"$OPENCLAW_LOG" | tr -d ' ')" 0

# An old NVIDIA registration is replaced.
python3 - "$sb" <<'PY'
import json, sys
p = sys.argv[1] + "/.openclaw/openclaw.json"
c = json.load(open(p))
c["plugins"]["entries"]["memory-lancedb"]["config"]["embedding"] = {"apiKey": "nvapi-stand-in",
    "model": "nvidia/nemotron-3.5-embed-1b", "baseUrl": "https://integrate.api.nvidia.com/v1", "dimensions": 2048}
json.dump(c, open(p, "w"))
PY
: >"$OPENCLAW_LOG"
check "container: the NVIDIA registration is replaced" "$(cmd_memory_register)" ok
check "container: replaced with OpenRouter" "$(setv $E baseUrl)" https://openrouter.ai/api/v1

# The key in the environment wins over credentials.json.
: >"$OPENCLAW_LOG"
export OPENROUTER_API_KEY=sk-or-env
check "container: env key registers" "$(cmd_memory_register)" ok
check "container: env key is used first" "$(setv $E apiKey)" sk-or-env
unset OPENROUTER_API_KEY

# No OpenRouter key in the container: refused, nothing set, no NVIDIA fallback.
echo '{"NVIDIA_API_KEY":"nvapi-real"}' >"$sb/.nemoclaw/credentials.json"
: >"$OPENCLAW_LOG"
check "container: no OpenRouter key is reported" "$(cmd_memory_register)" bad
check "container: nothing set without a key" "$(wc -l <"$OPENCLAW_LOG" | tr -d ' ')" 0
rm "$sb/.nemoclaw/credentials.json"
check "container: no credentials.json is reported" "$(cmd_memory_register)" bad

# openclaw config set failing is not success.
echo '{"OPENROUTER_API_KEY":"sk-or-test"}' >"$sb/.nemoclaw/credentials.json"
export OPENCLAW_FAIL=1
check "container: a failed config set is not success" "$(cmd_memory_register)" bad
OPENCLAW_FAIL=""

# The gbrain preset lets the gateway's node POST only /api/v1/embeddings on openrouter.ai.
check "preset: node may POST OpenRouter embeddings, nothing else" "$(
  python3 - "$here/../nemoclaw-blueprint/policies/presets/gbrain.yaml" <<'PY' 2>&1
import re, sys
t = open(sys.argv[1]).read()
m = re.search(r"\n  chad_memory_openrouter_embeddings:\n(.*?)(?=\n  \w|\Z)", t, re.S)
if not m: print("no rule"); raise SystemExit
b = m.group(1)
hosts = re.findall(r"host: (\S+)", b)
rules = re.findall(r"allow: \{ method: (\w+), path: \"([^\"]+)\" \}", b)
bins = re.findall(r"path: (/\S+) \}", b)
print(hosts == ["openrouter.ai"] and rules == [("POST", "/api/v1/embeddings")]
      and bins == ["/usr/local/bin/node", "/usr/bin/node"] and "tls: terminate" in b)
PY
)" True
exit "$fail"
