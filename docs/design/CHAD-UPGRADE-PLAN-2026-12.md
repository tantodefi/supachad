<!-- SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved. -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

# Chad platform upgrade plan (December 2026)

Status on 15 Dec 2026: plan written, preflight checked, and the Stage 1 staging rehearsal run on a
throwaway `chad-next` (see "Rehearsal results"). Live Chad was not changed; its settings and
containers matched the pre-rehearsal snapshot afterwards.

This plan builds on [OPENSHELL-0116-MIGRATION.md](OPENSHELL-0116-MIGRATION.md). That log holds the
October runbook, proven step by step on a parallel `chad-next` sandbox, and the three October
cutover attempts. Read it before running anything here.

## Where Chad is today

| Part | Running | Our line expects | Latest upstream |
|---|---|---|---|
| OpenShell gateway (cluster image) | `cluster:0.0.20` (k8s pod model) | 0.0.116 (`blueprint.yaml` min = max) | 0.1.12 (8 Dec) |
| OpenShell CLI on the host | 0.0.36 (`~/.local/bin/openshell`) | 0.0.116 (installed by Homebrew, unused by live) | 0.1.12 |
| NemoClaw | chad-dev (`upstream/v0` + 283 Chad commits) | — | `v0` branch (14 Dec), `v0.1.0` release (3 Dec, pins OpenShell 0.1.10) |
| OpenClaw in the sandbox | 2026.4.24 | — | — |

Symptoms of the gap seen on 15 Dec:

- `nemoclaw inference set` fails before changing anything: it calls `openshell provider profile`,
  which the 0.0.36 CLI does not have. Model switches are done by hand until the upgrade.
- OpenShell 0.0.20 and 0.0.116 both force one model for every agent request (`inference set
  --model` is "Model identifier to force for generation calls"). Chad cannot use a second model,
  such as nemotron-3-ultra for a "deep" mode, through `inference.local`.

## Two stages, not one jump

`v0.1.0` is not a newer commit on our line. It is a separate release line: 1,454 commits that
chad-dev lacks, while chad-dev has 6,805 that `v0.1.0` lacks, and its `blueprint.yaml` has no
OpenShell pins. Going straight from 0.0.20 to 0.1.x would combine the October migration with a
port of 283 Chad commits onto a different codebase. Split it:

### Stage 1: OpenShell 0.0.116 on our current line (do first)

This is the October runbook, which upstream `v0` and chad-dev both pin. What it changes:

- The sandbox moves from a k8s pod (`cluster:0.0.20`) to a docker-driver container served by a
  native gateway on 8080.
- Credentials move from `/sandbox/.nemoclaw/credentials.json` into the OpenShell provider vault.
  Live already has `chad-brave-search`, `chad-github`, `chad-proton-user`, `chad-proton-pass`,
  `chad-invoker`, `chad-anthropic` and `chad-nvidia-scripts` there (checked 15 Dec). Scripts read
  env first and fall back to the file; the env-first conformance guard in
  `scripts/run-chad-tests.sh` passes.
- `nemoclaw inference set` works again, so model changes go through the supported command.

Gains: a supported, current platform for our line; model switching that updates the gateway,
agent config and registry together; container ops that the October fixes already cover.

Also gives a second agent model. The forced `inference.local` route is what blocks it today. After
onboarding, the agent's provider calls NVIDIA directly (`integrate.api.nvidia.com`, key injected by
the gateway), and a per-run `openclaw agent --model inference/nvidia/nemotron-3-ultra-550b-a55b` was
served by ultra in the rehearsal. "Chad Deep" then needs only a shim change: pass `--model` when
the deep model is selected in Open WebUI.

### Stage 2: NemoClaw v0.1.x with OpenShell 0.1.10+ (evaluate after Stage 1)

- A port, not a merge: rebase or re-apply the 283 Chad commits onto the `v0.1` line, or wait until
  upstream folds `v0` into it.
- OpenShell 0.1.0 removed managed inference routes ("refactor(inference): remove managed inference
  routes", OpenShell#3195). The v0.1 docs describe multi-agent and two-model setups. A second model
  no longer depends on Stage 2 (see Stage 1).
- Start with a read-only diff of the v0.1 onboard, sandbox and credential model against our scripts
  (`chad-ops.sh`, `chad-deploy.sh`, the shim, watchdogs), then a staging sandbox.

## Preflight checks (15 Dec, read-only)

| Check | Result |
|---|---|
| Staging gateway `nemoclaw-8088` (0.0.116, launch agent `dev.nemoclaw.openshell-gateway-8088`) | Running, reachable with the 0.0.116 CLI |
| Old `chad-next` staging sandbox | Phase `Error`, container exited 8 weeks ago |
| Live gateway service `dev.nemoclaw.openshell-gateway` (0.0.116 on 8080) | Disabled, as the October rollback requires |
| Homebrew OpenShell service label `sh.brew.openshell` | Enabled, not loaded, no plist installed |
| Free disk | 29 GiB; Docker has 14.8 GiB of reclaimable images |
| Latest full `/sandbox` tarball | `backups/chad-cutover-20261014T024213Z.tar.gz` (2 months old) |
| Daily GitHub state backup | launch agent `dev.nemoclaw.chad-backup` enabled |
| gbrain runtime in the Dockerfile | Not baked in (still a runtime copy, as the October TODO says) |
| Files under `scripts/` that mention `credentials.json` | 23 (mostly env-first with file fallback) |
| Deploy drift | `chad-deploy.sh --verify`: 74 matched, 0 drift (after the mode fix in PR #9) |

## Rehearsal results (15 Dec, staging gateway 8088, throwaway `chad-next`)

| Step | Result |
|---|---|
| Guards | `sh.brew.openshell` disabled for the run and re-enabled after; port 8080 watched every 10 s: only the cluster's Docker listener, throughout |
| Onboard (0.0.116, today's live checkout, model super-vl) | `Deployment verified`. It reused the running `nemoclaw-8088` gateway and never touched the Homebrew service |
| Sandbox image | Built locally (no compatible published base image); OpenClaw 2026.10.5 |
| `chad-deploy.sh --push` (container mode) | 74 pushed, then `--verify` 74 matched, 0 drift (content and mode) |
| `chown`, `skills-register`, `mcp-register`, `bonjour-off` | OK |
| `gbrain-fix` | gbrain does not answer: the runtime is not in the image (October TODO) |
| `memory-register` | Skipped by design: memory-lancedb is not verified on OpenClaw 2026.10.5 |
| Agent reply, default model | `status=ok`, super-vl, "ready", 16 s |
| Agent reply, `--model` ultra | `status=ok`, nemotron-3-ultra-550b-a55b, "ready", 4 s |
| webui MCP server | No start failures in the agent log |
| Teardown | `chad-next` deleted; `nemoclaw-8088` left running as before; live settings, registry, CLI binary and containers unchanged |

Problems found, to fix before the cutover:

1. **`openshell sandbox exec` hangs on long agent runs.** Short commands return; an `openclaw agent`
   run through exec never returns and its output files are never written. The same command run in
   the sandbox's network namespace (`docker exec -u 0 <container> nsenter -t <gateway pid> -n --
   setpriv --reuid=<sandbox> …`) answered in 16 s. The shim runs inside the sandbox and is not
   affected; `chad-ops` steps that run long commands through `sshp` may be.
2. **gbrain is not in the image.** Bake gbrain and bun into the Dockerfile, or keep the October
   step 8 runtime copy.
3. **memory-lancedb is unverified on OpenClaw 2026.10.5.** Until verified, Chad would lose memory
   auto-recall and capture after the cutover.
4. **Stale provider on a reused gateway.** Onboard refuses a provider (`nemoclaw-nvidia-prod-v1`)
   that it has no ownership record for. On staging the October sandbox and provider were deleted
   first. Expect the same on any gateway that kept old state.
5. **Rehearsal setup needs Docker's CLI settings** in the throwaway `HOME` (`cli-plugins`, `run`,
   `contexts`, `buildx` linked, `config.json` copied) and `/usr/local/bin` on `PATH`.

Not tested: the shim and Open WebUI end to end, credential injection for Chad's own secrets, cron
jobs, and restoring gbrain memory. All need Chad's credentials or data in staging.

## Rehearsal procedure (staging only, live untouched)

1. Snapshot live: hashes of `~/.config/openshell/**`, `~/.nemoclaw/sandboxes.json` and
   `~/.local/bin/openshell` (32218960 bytes, sha256 `76359aa2a3b7…`); `docker ps`.
2. Guards: disable `sh.brew.openshell`; watch port 8080 and stop at once if anything other than the
   cluster's Docker listener appears.
3. Throwaway `HOME` (`mktemp -d ~/.nemoclaw-test-home-XXXXXX`, mode 700) with a copy of
   `~/.config/openshell`, so gateway enrolment and NemoClaw state never touch live files. In the
   copy, delete the live `nemoclaw` (8080) gateway entry and make `nemoclaw-8088` active, so nothing
   in the rehearsal can reach live Chad. Link `~/.docker/{cli-plugins,run,contexts,buildx}`, copy
   `~/.docker/config.json`, and put `/usr/local/bin` on `PATH`, or onboard reports Docker missing.
4. Onboard on staging:
   `NEMOCLAW_GATEWAY_PORT=8088 NEMOCLAW_OPENSHELL_BIN=/opt/homebrew/opt/openshell/bin/openshell
   NEMOCLAW_PROVIDER=build NEMOCLAW_MODEL=nvidia/nemotron-3.5-super-vl-120b-a12b
   NEMOCLAW_IGNORE_RUNTIME_RESOURCES=1 nemoclaw onboard --non-interactive
   --yes-i-accept-third-party-software --recreate-sandbox --name chad-next
   --control-ui-port 18792 --from ~/.nemoclaw/source/Dockerfile`
   (18792 keeps clear of live's 18789 forward.)
5. `CHAD_DEPLOY_VIA=container CHAD_SANDBOX=chad-next chad-deploy.sh --push`, then `--verify`.
   If onboard refuses a provider it has no ownership record for, delete the old staging sandbox and
   that provider on `nemoclaw-8088` first.
6. Run only the recover steps with no outside effects: `chown`, `gbrain-fix`, `skills-register`,
   `mcp-register`, `memory-register`, `bonjour-off`. Do not run `cron-reload`, `creds-sync`,
   `gh-auth` or `proton-wrap`: a second Chad with Chad's jobs and logins would send mail, triage
   issues and notify people twice.
7. Tests: the agent answers with its default model and with `--model` ultra (run it in the
   sandbox's network namespace until the exec hang is fixed); the webui MCP server starts; the shim
   answers on a forward to a spare host port (for example 18901), never 8901.
8. Teardown: delete the `chad-next` sandbox; leave `nemoclaw-8088` running as it was; re-enable
   `sh.brew.openshell`; remove the throwaway `HOME` (`chmod -R u+w` first); compare every snapshot
   from step 1.

## Cutover (live, after a clean rehearsal)

Follow "Cutover sequence" steps 1–12 in
[OPENSHELL-0116-MIGRATION.md](OPENSHELL-0116-MIGRATION.md#cutover-sequence-destructive--live-chad-down-during-it-rollback--restart-the-0020-cluster),
with these changes since October:

- Step 1: take a fresh full `/sandbox` tarball; the newest is two months old.
- Step 6: model `nvidia/nemotron-3.5-super-vl-120b-a12b`; `nemotron-3-super-120b-a12b` is no
  longer on NVIDIA's live list.
- Step 7: the deploy now checks file modes too (PR #9), so a copy that drops `+x` shows as drift.
- Step 11: the Open WebUI side is unchanged: the shim stays on host 8901 behind the access guard.
- Announce a window to operators; Chad is down from step 3 until step 12 passes.

Rollback is unchanged: `launchctl bootout` and `launchctl disable` the 0.0.116 gateway, `docker
start openshell-cluster-nemoclaw`, `chad-ops cli-mtls`, reload the watchdogs. The cluster is stopped,
not deleted, so Chad is back on 0.0.20 in one to two minutes.

## Keeping Chad current

### Every part of the stack (15 Dec)

| Part | Running | Latest | How it updates today |
|---|---|---|---|
| NemoClaw (fork `chad-dev`) | Live checkout on `chad/owui-base-access-20261214`, `dist/` built 7 commits behind chad-dev | `upstream/v0` (14 Dec) | Weekly job `dev.nemoclaw.chad-upstream-sync` (Mon 09:00) opens a sync PR; a person merges; nothing switches the live checkout or rebuilds `dist/` |
| OpenShell gateway / CLI | `cluster:0.0.20` / 0.0.36 | 0.1.12 (our line pins 0.0.116) | Manual migration (this plan) |
| OpenClaw (in the sandbox) | 2026.4.24 | 2026.12.12; `Dockerfile.base` pins 2026.10.5 | Only when the sandbox is rebuilt |
| mcporter (in the sandbox) | pinned 0.7.3 | 0.18.0 | `Dockerfile.base` pin, rebuild |
| bun / gbrain runtime | bun 1.3.13, gbrain copied in by hand | bun 1.4.5; upstream gbrain 0.60.851 (we run the `tantodefi/gbrain` fork) | Manual copy (October TODO: bake into the Dockerfile) |
| Open WebUI | `coi-v0.11.4` (local image, `Dockerfile.coi`) | v0.14.0 | Manual: bump the base in `Dockerfile.coi`, rebuild, migrate the DB |
| cloudflared | `cloudflare/cloudflared:latest`, pulled 9 Mar | 2026.12.0 | Never: a floating tag is not re-pulled |
| SearXNG | `searxng/searxng:latest`, pulled 22 Aug | rolling | Never, same reason |
| NVIDIA model list | daily | — | `nvidia-liveness` 04:00 and `chad-models-refresh` 04:45 (working) |
| LM Studio | 0.4.29 | — | App's own updater |
| Docker Desktop | 29.10.1 | — | App's own updater |
| Homebrew packages | 20+ outdated, including `cloudflared`, `gh`, `git` | — | Manual `brew upgrade` |

### Next to-dos, in order

1. Merge PR #9 (deploy checks file modes), then switch the live checkout to `chad-dev` and
   rebuild `dist/`, so live runs what is merged.
2. Fix the rehearsal findings: the exec hang (or move long `chad-ops` steps off `sshp`), bake
   gbrain into the image, verify memory-lancedb on OpenClaw 2026.10.5. Then repeat the rehearsal
   with the shim, Open WebUI and a copy of Chad's memory.
3. Stage 1 cutover to OpenShell 0.0.116 in an announced window. This also brings OpenClaw to the
   v0 pin (2026.10.5) and makes `nemoclaw inference set` work. Then add "Chad Deep" (shim passes
   `--model` for the deep model).
4. Pin the floating images (`cloudflared`, `searxng`) to explicit versions in
   `docker-compose.yml`, so updates become visible, reviewable bumps instead of never happening.
5. Bake gbrain and bun into the Dockerfile (October TODO), so a rebuild no longer needs a hand copy.
6. Open WebUI v0.11.4 → v0.14.0: rebuild `Dockerfile.coi` on the new base; back up `webui.db`;
   check the "coi" patches, the shim, the access guard and the tiers script; then switch.
7. Bump the in-sandbox pins (OpenClaw, mcporter) past upstream's pins only after Stage 1, as
   separate PRs, each through the staging sandbox.
8. Stage 2: diff the NemoClaw v0.1 line against Chad's scripts and decide port vs wait.

### Regular sync process

- **Weekly, automatic (report only):** extend the Monday `chad-upstream-sync` job into a version
  report. For each row above it compares running with latest and opens one PR per pin bump
  (compose image tags, `Dockerfile.coi` base, `Dockerfile.base` ARGs), plus the existing NemoClaw
  sync PR. It never deploys and never merges.
- **Monthly, by a person (maintenance window):** merge the month's bump PRs, rebuild the
  `chad-next` staging sandbox on gateway 8088 from `chad-dev`, run the rehearsal tests, then roll
  the same build to live. The rollback is to keep the previous image and sandbox until the new one
  passes.
- **Daily, automatic (already running):** NVIDIA model liveness and model refresh.
- **After every merge to `chad-dev`:** `chad-deploy.sh --verify` against live; drift (content or
  mode) means live is not running what was merged.

## Decisions for the owner

1. Approve the second rehearsal with Chad's memory, credentials and the shim in staging (no cron
   jobs), once the findings above are fixed.
2. After it passes, pick a cutover window.
3. Stage 2: whether to port Chad to the v0.1 line, or wait for upstream to merge `v0` into it.
