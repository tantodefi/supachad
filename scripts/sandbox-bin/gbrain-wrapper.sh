#!/bin/sh
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# gbrain wrapper — pulls embedder config from /sandbox/.gbrain/config.json and
# exports the env vars that gbrain (and the OpenAI SDK underneath it) reads.
#
# Why a wrapper at all:
#   - gbrain v0.14.x reads OPENAI_API_KEY / OPENAI_BASE_URL from the
#     environment. Cron sessions don't inherit interactive env, so without
#     this shim embeddings fail with "OPENAI_API_KEY environment variable
#     is missing".
#   - The old v0.14 runtime (tantodefi/gbrain fork, retired) also honored
#     GBRAIN_EMBED_MODEL / GBRAIN_EMBED_DIMENSIONS / GBRAIN_EMBED_INPUT_TYPE.
#     Chad now runs upstream garrytan/gbrain (scripts/gbrain-patches/runtime.lock),
#     which uses its native `nvidia:` recipe and NVIDIA_API_KEY (see below).
#
# Config file shape (written by chad-setup.sh, see step 3b):
#   {
#     "engine": "pglite",
#     "database_path": "/sandbox/.gbrain/brain.pglite",
#     "openai_api_key": "<NVIDIA_API_KEY or sk-...>",
#     "openai_base_url": "https://integrate.api.nvidia.com/v1",
#     "embed_model": "nvidia/llama-nemotron-embed-1b-v2",
#     "embed_dimensions": "1536",
#     "embed_input_type": "passage"
#   }
#
# Deployed by chad-setup.sh via base64 + kubectl exec. The renamed
# original lives at /usr/local/bin/gbrain-bin.

CFG=/sandbox/.gbrain/config.json

if [ -f "$CFG" ]; then
  CFG_EXPORTS=$(
    python3 - <<'PY' 2>/dev/null
import json, os, shlex
try:
  c = json.load(open(os.environ.get('CFG','/sandbox/.gbrain/config.json')))
except Exception:
  raise SystemExit
mapping = {
  'openai_api_key':    'OPENAI_API_KEY',
  'openai_base_url':   'OPENAI_BASE_URL',
  'embed_model':       'GBRAIN_EMBED_MODEL',
  'embed_dimensions':  'GBRAIN_EMBED_DIMENSIONS',
  'embed_input_type':  'GBRAIN_EMBED_INPUT_TYPE',
}
for k, env in mapping.items():
  v = c.get(k)
  if v not in (None, ''):
    print(f'export {env}={shlex.quote(str(v))}')
PY
  )
  eval "$CFG_EXPORTS"
fi

# OpenAI SDK refuses to construct a client without OPENAI_API_KEY even when
# the endpoint doesn't require auth.
: "${OPENAI_API_KEY:=unused}"
export OPENAI_API_KEY

# gbrain >= 0.60 uses its native `nvidia:` embedding recipe, which reads
# NVIDIA_API_KEY from the environment (it refuses an api key in config.json).
# Source it from the pod creds (same place `chad-ops gbrain-config` reads),
# falling back to the legacy openai_api_key exported above. The legacy
# OPENAI_*/GBRAIN_EMBED_* exports are kept so a 0.14 runtime still works
# until the cutover; 0.60 ignores them.
if [ -z "${NVIDIA_API_KEY:-}" ]; then
  NVIDIA_API_KEY=$(python3 -c 'import json;print(json.load(open("/sandbox/.nemoclaw/credentials.json")).get("NVIDIA_API_KEY",""))' 2>/dev/null)
  [ -n "$NVIDIA_API_KEY" ] || [ "$OPENAI_API_KEY" = unused ] || NVIDIA_API_KEY=$OPENAI_API_KEY
fi
export NVIDIA_API_KEY
# Chad's embedder since 2026-12-22 is openrouter:openai/text-embedding-3-small
# (NVIDIA's hosted embed models went DEGRADED / not found for the account).
if [ -z "${OPENROUTER_API_KEY:-}" ]; then
  OPENROUTER_API_KEY=$(python3 -c 'import json;print(json.load(open("/sandbox/.nemoclaw/credentials.json")).get("OPENROUTER_API_KEY",""))' 2>/dev/null)
fi
[ -n "$OPENROUTER_API_KEY" ] && export OPENROUTER_API_KEY

# gbrain >= 0.60 needs bun >= 1.4.4, but /usr/local/bin/bun stays at the image's
# version: OpenShell pins each egress binary's sha256 on first use (in the
# supervisor's memory) and denies a changed hash at the same path ("Binary
# integrity violation ... hash changed"), which would break every other preset
# that allows bun. So the newer bun is installed AS /usr/local/bin/gbrain-bin
# (already on the gbrain preset's binaries list) and runs cli.ts directly.
# A 0.14-era gbrain-bin was a `exec bun cli.ts` shell stub; both forms accept
# the script path below.
GBRAIN_CLI=/usr/local/lib/gbrain/node_modules/gbrain/src/cli.ts
if head -c 2 /usr/local/bin/gbrain-bin 2>/dev/null | grep -q '^#!'; then
  exec /usr/local/bin/gbrain-bin "$@"
fi
exec /usr/local/bin/gbrain-bin "$GBRAIN_CLI" "$@"
