#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-ops memory-register, with the pod replaced by stubs: the plugin patch must
# make nemotron-3.5 requests valid, and a failed registration must not say "ok".
# Set MEMORY_PLUGIN_SRC to test the patch against a real copy of the plugin.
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
eval "$(sed -n -e "/^MEMORY_PLUGIN_PATCH='/,/echo patched'\$/p" -e '/^cmd_memory_register() {/,/^}/p' "$here/chad-ops.sh")"
step() { :; }
ok() { echo "ok"; }
warn() { echo "warn"; }
bad() { echo "bad"; }

export MEMORY_PLUGIN_FILE="$tmp/index.js"
if [ -n "${MEMORY_PLUGIN_SRC:-}" ]; then cp "$MEMORY_PLUGIN_SRC" "$MEMORY_PLUGIN_FILE"; else
  cat >"$MEMORY_PLUGIN_FILE" <<'JS'
var Embeddings = class {
	constructor(apiKey, model, baseUrl, dimensions) {
		this.model = model;
		this.dimensions = dimensions;
		this.client = new OpenAI({
			apiKey,
			baseURL: baseUrl
		});
	}
	async embed(text) {
		const params = {
			model: this.model,
			input: text
		};
		if (this.dimensions) params.dimensions = this.dimensions;
		ensureGlobalUndiciEnvProxyDispatcher();
		return (await this.client.embeddings.create(params)).data[0].embedding;
	}
};
JS
fi
check "patch applies" "$(sh -c "$MEMORY_PLUGIN_PATCH")" patched
check "patch is idempotent" "$(sh -c "$MEMORY_PLUGIN_PATCH") $(grep -c 'params.input_type' "$MEMORY_PLUGIN_FILE")" "patched 1"
sent() {
  {
    echo 'let seen; const ensureGlobalUndiciEnvProxyDispatcher = () => {};
class OpenAI { embeddings = { create: async (p) => { seen = p; return { data: [{ embedding: [] }] }; } }; }'
    sed -n '/^var Embeddings = class {/,/^};/p' "$MEMORY_PLUGIN_FILE"
    echo "await new Embeddings('k', '$1', 'u', 2048).embed('hi'); console.log(JSON.stringify(seen));"
  } >"$tmp/run.mjs"
  node "$tmp/run.mjs"
}
check "nemotron-3.5 request has input_type" "$(sent nvidia/nemotron-3.5-embed-1b)" \
  '{"model":"nvidia/nemotron-3.5-embed-1b","input":"hi","dimensions":2048,"input_type":"query"}'
check "other models are untouched" "$(sent other/model)" '{"model":"other/model","input":"hi","dimensions":2048}'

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
