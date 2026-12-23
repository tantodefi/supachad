<!-- SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved. -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

# gbrain patches

Chad runs gbrain v0.60.767.0, the upstream release. Upstream now has a native `nvidia:` embedding recipe: it reads `NVIDIA_API_KEY`, sends `input_type` passage/query correctly, and passes `dimensions`. The old source overlays (`embedding.ts`, `pglite-schema.ts`, which made the v0.14 embedder configurable through env vars) are retired.

**Current embedder (since 2026-12-22):** `openrouter:openai/text-embedding-3-small` at 1536 dimensions, through gbrain's native `openrouter` recipe with `OPENROUTER_API_KEY`. None of NVIDIA's hosted embedding models worked for Chad's account: nemotron-3.5-embed-1b and -8b answered 400 "DEGRADED function cannot be invoked", and the other listed models answered "Not found for account". The nemotron-3.5 patch below stays, so a move back to NVIDIA is one `gbrain migrate embeddings --to nvidia:nvidia/nemotron-3.5-embed-1b --dim 1536` once those models answer again.

## `0001-nvidia-nemotron-3.5-embed.patch`

This patch adds `nvidia/nemotron-3.5-embed-1b` and `nvidia/nemotron-3.5-embed-8b` to the NVIDIA recipe (`src/core/ai/recipes/nvidia.ts`) and to its dimension tables (`src/core/ai/dims.ts`). It changes data only, and the upstream recipe tests pass with it applied.

**Why it's needed:** on 2026-11-24 `integrate.api.nvidia.com` returned 410 Gone for `llama-nemotron-embed-1b-v2` and for `nemotron-3-embed-1b`. The Nemotron 3.5 family is the hosted successor, but v0.60.767.0 doesn't list it, so `gbrain init` refuses the model.

**Chad's config:** `nvidia:nemotron-3.5-embed-1b` at **1536** dimensions. 1536 is under pgvector's 2000-dimension HNSW cap, so the vector index works again. The earlier vector(2048) brain could not build that index.

The patch can be dropped once upstream ships these models. To check, run `grep nemotron-3.5 src/core/ai/recipes/nvidia.ts` in a new release.

## Building the runtime

The chad image ships neither gbrain nor bun. `chad-ops runtime-bins` (part of `chad-ops recover`) copies them in from `~/.nemoclaw/cache/runtime-bins/`:

- `gbrain-lib.tgz` extracts to `/usr/local/lib/gbrain`.
- `gbrain-bin` is bun >= 1.4.4. gbrain >= 0.60 needs it, and it runs gbrain's `cli.ts`.
- `bun` is installed as `/usr/local/bin/bun`.

Pins live in `runtime.lock`: the upstream tag and commit, and the sha256 of each bun release zip and binary. `runtime-bins` refuses a cached `bun` or `gbrain-bin` that doesn't match them. It also refuses a `gbrain-lib.tgz` that doesn't match its `.sha256` file.

To build all three:

```sh
scripts/gbrain-patches/build-runtime.sh            # → ~/.nemoclaw/cache/runtime-bins-build
```

The script:

1. Checks out the pinned commit and confirms the tag points at it.
2. Applies every `*.patch` in this directory.
3. Runs `bun install --frozen-lockfile --production` in the sandbox's base image.
4. Smoke-tests `gbrain --version`.
5. Packs a root-owned tarball.

It never writes the live cache. Copy the files over yourself and keep the old ones.

Check: a build of v0.60.767.0 with the patch is file-for-file identical to the hand-built cache Chad ran from 2026-11-24.

To move gbrain to a newer release:

1. Change `GBRAIN_TAG`, `GBRAIN_COMMIT` and `GBRAIN_VERSION` together.
2. Rebuild.
3. Check whether the patch is still needed.
4. Rehearse with `chad-staging.sh` before live.

## CLI changes from 0.14 that scripts depend on

- `gbrain embed --stale` now asks for approval before paid provider calls. Scripts pass `--yes`.
- `gbrain delete <slug>` needs an expected revision. Scripts pass `--force`. It soft-deletes, and the page can be recovered for 72 hours.
- `gbrain init` no longer rewrites `config.json`. The `chad-ops gbrain-config` workaround for that is now only a check.
