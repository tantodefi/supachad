<!-- SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved. -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

# gbrain patches

Chad runs gbrain v0.60.767.0, the upstream release. Upstream now has a native `nvidia:` embedding recipe: it reads `NVIDIA_API_KEY`, sends `input_type` passage/query correctly, and passes `dimensions`. The old source overlays (`embedding.ts`, `pglite-schema.ts`, which made the v0.14 embedder configurable through env vars) are retired.

## `0001-nvidia-nemotron-3.5-embed.patch`

This patch adds `nvidia/nemotron-3.5-embed-1b` and `nvidia/nemotron-3.5-embed-8b` to the NVIDIA recipe (`src/core/ai/recipes/nvidia.ts`) and to its dimension tables (`src/core/ai/dims.ts`). It changes data only, and the upstream recipe tests pass with it applied.

**Why it's needed:** on 2026-11-24 `integrate.api.nvidia.com` returned 410 Gone for `llama-nemotron-embed-1b-v2` and for `nemotron-3-embed-1b`. The Nemotron 3.5 family is the hosted successor, but v0.60.767.0 doesn't list it, so `gbrain init` refuses the model.

**Chad's config:** `nvidia:nemotron-3.5-embed-1b` at **1536** dimensions. 1536 is under pgvector's 2000-dimension HNSW cap, so the vector index works again. The earlier vector(2048) brain could not build that index.

The patch can be dropped once upstream ships these models. To check, run `grep nemotron-3.5 src/core/ai/recipes/nvidia.ts` in a new release.

## Building the runtime

The chad image ships neither gbrain nor bun. `chad-ops recover` copies both in from `~/.nemoclaw/cache/runtime-bins/` (`bun`, plus `gbrain-lib.tgz`, which extracts to `/usr/local/lib/gbrain`). To rebuild `gbrain-lib.tgz`:

1. Check out the gbrain release tag.
2. `git am` this patch.
3. `bun install` for linux-arm64.
4. Tar it as `gbrain/node_modules/gbrain`, the layout `/usr/local/bin/gbrain-bin` expects.

gbrain >= 0.60 requires bun >= 1.4.4.

`gbrain-wrapper.sh` (installed as `/usr/local/bin/gbrain`) exports `NVIDIA_API_KEY` from `/sandbox/.nemoclaw/credentials.json`.

## CLI changes from 0.14 that scripts depend on

- `gbrain embed --stale` now asks for approval before paid provider calls. Scripts pass `--yes`.
- `gbrain delete <slug>` needs an expected revision. Scripts pass `--force`. It soft-deletes, and the page can be recovered for 72 hours.
- `gbrain init` no longer rewrites `config.json`. The `chad-ops gbrain-config` workaround for that is now only a check.
