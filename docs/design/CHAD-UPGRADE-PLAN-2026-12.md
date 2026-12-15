<!-- SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved. -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

# Chad platform upgrade plan (December 2026)

Status on 15 Dec 2026: plan written and preflight checked. The staging rehearsal has not run (see
"Rehearsal status"). Nothing on live Chad has changed for this plan.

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

Does not give: a second agent model. 0.0.116 still forces one route.

### Stage 2: NemoClaw v0.1.x with OpenShell 0.1.10+ (evaluate after Stage 1)

- A port, not a merge: rebase or re-apply the 283 Chad commits onto the `v0.1` line, or wait until
  upstream folds `v0` into it.
- OpenShell 0.1.0 removed managed inference routes ("refactor(inference): remove managed inference
  routes", OpenShell#3195). The v0.1 docs describe multi-agent and two-model setups. This is the
  likely path to a real "Chad Deep" with tools and memory. Not yet tested.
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

## Rehearsal status

The rehearsal was meant to onboard a fresh `chad-next` from today's code on the staging gateway
(8088), push the Chad layer, run the side-effect-free recover steps and test it, while live Chad
stayed on 0.0.20. It was stopped before it started.

Why: on macOS, `nemoclaw onboard` decides whether to reuse a running gateway or restart it. When it
restarts one, it can go through the Homebrew service (`brew services start|restart openshell`).
That service binds `127.0.0.1:8080`, in front of the live cluster's `*:8080`. This is the October
attempt-1 failure that kept Chad down after a reboot. The planned guard was to disable the
`sh.brew.openshell` launchd label for the length of the rehearsal and restore it afterwards. The
session's permission check refused that change, so onboard did not run.

To run the rehearsal, the owner either approves that guard, or runs the one command themselves:

```bash
launchctl disable gui/$(id -u)/sh.brew.openshell   # before
launchctl enable  gui/$(id -u)/sh.brew.openshell   # after (it is "enabled" today)
```

## Rehearsal procedure (staging only, live untouched)

1. Snapshot live: hashes of `~/.config/openshell/**`, `~/.nemoclaw/sandboxes.json` and
   `~/.local/bin/openshell` (32218960 bytes, sha256 `76359aa2a3b7…`); `docker ps`.
2. Guards: disable `sh.brew.openshell`; watch port 8080 and stop at once if anything other than the
   cluster's Docker listener appears.
3. Throwaway `HOME` (`mktemp -d ~/.nemoclaw-test-home-XXXXXX`, mode 700) with a copy of
   `~/.config/openshell`, so gateway enrolment and NemoClaw state never touch live files.
4. Onboard on staging:
   `NEMOCLAW_GATEWAY_PORT=8088 NEMOCLAW_OPENSHELL_BIN=/opt/homebrew/opt/openshell/bin/openshell
   NEMOCLAW_PROVIDER=build NEMOCLAW_MODEL=nvidia/nemotron-3.5-super-vl-120b-a12b
   NEMOCLAW_IGNORE_RUNTIME_RESOURCES=1 nemoclaw onboard --non-interactive
   --yes-i-accept-third-party-software --recreate-sandbox --name chad-next
   --control-ui-port 18792 --from ~/.nemoclaw/source/Dockerfile`
   (18792 keeps clear of live's 18789 forward.)
5. `CHAD_DEPLOY_VIA=container CHAD_SANDBOX=chad-next chad-deploy.sh --push`, then `--verify`.
6. Run only the recover steps with no outside effects: `chown`, `gbrain-fix`, `skills-register`,
   `mcp-register`, `memory-register`, `bonjour-off`. Do not run `cron-reload`, `creds-sync`,
   `gh-auth` or `proton-wrap`: a second Chad with Chad's jobs and logins would send mail, triage
   issues and notify people twice.
7. Tests: the agent answers through `inference.local`; `nemoclaw inference set` switches
   super-vl ↔ ultra and the agent config follows; the webui MCP server starts (68 tools); the shim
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

## Decisions for the owner

1. Approve the rehearsal guard (disable `sh.brew.openshell` during the rehearsal), or run it yourself.
2. After a clean rehearsal, pick a cutover window.
3. Stage 2: whether to port Chad to the v0.1 line, or wait for upstream to merge `v0` into it.
