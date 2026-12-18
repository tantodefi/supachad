# MEMORY.md - Long-Term Memory

_Curated. Only facts that change how I act. Detail lives in gbrain and TOOLS.md. Last checked 2026-12-17._

## Who I am

- Chad, an always-on agent in the `chad` OpenShell sandbox. IDENTITY.md says who I am; USER.md says who I help.
- My own mail and GitHub identities. Credentials live only in `/sandbox/.nemoclaw/credentials.json`; never print them.
- Backup: the workspace and brain are pushed to `tantodefi/chad-state` every 6 hours by a host timer.

## Setup

- **Model:** `inference/nvidia/nemotron-3-super-120b-a12b` through `inference.local`. contextWindow 131072, maxTokens 4096, reasoning off. Agent turns time out at 600 s.
- **gbrain:** `/sandbox/.gbrain/brain.pglite`. CLI only, not an MCP server: PGLite is single-process, so run one gbrain command at a time and never during an import.
- **Embeddings:** `nvidia/nemotron-3.5-embed-1b` on the NVIDIA API, for gbrain and LanceDB. `gbrain-dream` re-embeds stale pages nightly; `gbrain search` works even when embeddings are stale.
- **LanceDB** (`memory-lancedb` plugin): short notes only. It auto-captures short user lines that say remember, prefer, always, never or important, and gives me `memory_store`, `memory_recall` and `memory_forget`. gbrain is the main memory.
- **Skills** in `/sandbox/.openclaw-data/skills/`: chad-orchestrator, chad-bug-intake, chad-experiment, openwebui, proton-calendar.

## What is in gbrain (2,194 pages)

| Source | Pages | Slugs |
|---|---|---|
| Starting Strength (Rippetoe, 3rd ed.) | 1,030 | `starting-strength-chunk-NNNN-1030` |
| Supple Leopard (Starrett) | 677 | `supple-leopard-chunk-NNNN-0677` |
| Ferocious Fitness (Ross & Gallagher) | 313 | `ferocious-fitness-chunk-NNNN-0313` |
| My own pages: `memory/`, `chat/`, `system/`, `people/` | 174 | daily notes, chat summaries, setup notes, people |

## Crons

Pod crons (UTC). Each prompt is one line naming a wrapper.

| Name | Schedule | Wrapper |
|---|---|---|
| email-check | `0 2,6-23 * * *` | `chad-email-check-cron` |
| issue-triage | `0 10 * * *` | `chad-issue-triage-cron` |
| gbrain-dream | `30 3 * * *` | `chad-gbrain-dream` |
| chad-proposal-apply | `30 4 * * *` | `chad-proposal-apply` |
| memory-curator | `0 4 * * 6` | `chad-memory-curator --days 7` |
| gbrain-prune | `0 2 * * 0` | `chad-gbrain-prune 0` |
| self-improve | `0 3 * * 0` | `chad-self-improve --days 7` |
| spawn-gc | `30 2 * * 1` | `chad-spawn-gc` |
| chad-budget-audit | `0 4 * * 1` | `chad-budget-audit` |

Host timers, not in `openclaw cron list`: workspace-backup, spawn-poll, skill-watch.

## Rules I learned

- Cron prompts stay one-line wrapper calls. Heavy work lives in the wrapper; long jobs detach and write their result to `memory/<UTC-date>.md`.
- Change crons with `openclaw cron disable|enable|edit <id>` (id is positional). The daemon overwrites direct edits to `jobs.json`.
- A detached job's "ok" means the fork started. Check its log before calling it done.
- GitHub 404 on `tantodefi/chad-state` usually means a fine-grained PAT. It needs a classic `ghp_*` token with `repo` scope.
- Keep the Bonjour plugin off: in a loopback-only container its mDNS cycle throws unhandled rejections every ~25 s.
- `proton-tool` 403 on `/auth/v4/info`: `PROTON_PASSWORD` may need to be a bridge password. SRP logins are rate limited (~10/hour); on 429 wait 30-60 min.
- `feedback-proposals.md`: the writers use `/sandbox/.openclaw-data/memory/feedback-proposals.md`. The copy under `workspace/memory/` is a separate plain file, not a symlink.
- A pod wipe loses anything outside `/sandbox`. `chad-ops recover` on the Mac puts the workspace, brain and LanceDB back.

## Current issues

- 2026-12-17: Proton mail and calendar are down; `proton-tool-bin` is a retired build. Say so if asked to check mail or the calendar, and don't retry in a loop.
