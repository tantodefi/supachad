<!--
SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
SPDX-License-Identifier: Apache-2.0
-->

# Chad long-term memory backups

Status: built on 2026-12-16 on branch `chad/memory-backup-plan-20261216`, not
installed. See [Turning it on](#turning-it-on).

## Why

On 2026-12-16 at about 02:02Z the live `chad` pod's agent container restarted
(restart 37). Restarts erase the pod's writable layer.

- Auto-recover restored the workspace, the queue and the cron jobs from
  `tantodefi/chad-state`.
- The gbrain brain import failed silently and was redone by hand: 2502 pages,
  0 errors, 0 embeddings.
- The LanceDB auto-capture memories, about 130 KB, were lost. Nothing has ever
  backed them up. That includes the 6-hourly GitHub backup, the October cutover
  tarball and the 2026-12-13 `pod-sandbox.tar`, whose `.openclaw-data` holds
  only 12 entries.
- A new LanceDB table was created at 02:36Z. By 18:40Z it held 0 rows: 48 KB
  of table structure, no memories.

## Where each kind of memory lives (live pod, OpenClaw 2026.4.x)

| Memory | Path in sandbox | Size now | Backed up today |
|---|---|---|---|
| LanceDB auto-capture and recall (`memory-lancedb` plugin) | `/sandbox/.openclaw-data/memory/lancedb/memories.lance/` (`dbPath` in `openclaw.json`) | 48 KB, 0 rows since the wipe | **No** |
| gbrain (pages, links, facts, chunks, embeddings) | `/sandbox/.gbrain/brain.pglite/` (PGLite), config in `/sandbox/.gbrain/config.json` | 185 MB, 2506 pages, 0 embedded | Pages only, as markdown, to `chad-state/brain/` every 6 h |
| Workspace memory notes | `/sandbox/.openclaw/workspace/` (`SOUL.md`, `MEMORY.md`, `memory/*.md` and so on) | 6.2 MB | Yes, `chad-state/workspace/` |
| Agent sessions, flows, hooks, identities, experiments | `/sandbox/.openclaw-data/{agents,flows,hooks,identities,state/experiments}` | small | Yes, `[runtime-dirs]` in `scripts/chad-workspace-files.txt` |
| Feedback proposals | `/sandbox/.openclaw-data/memory/feedback-proposals.md` | 28 KB | Yes, `[runtime]` |
| OpenClaw built-in memory index | `/sandbox/.openclaw/memory/main.sqlite` | 68 KB, image file from 2026-04-30 | No (unused while the memory slot is `memory-lancedb`) |

After the OpenShell 0.0.116 / OpenClaw 2026.10 cutover, `.openclaw-data` is
read-only. The LanceDB `dbPath` moves to `/sandbox/.openclaw/memory/lancedb`
(see `scripts/chad-ops.sh` `MEMORY_DB_CONTAINER`). The backup job must read
the path from `openclaw.json`, not hard-code it.

Mirrored on the Mac:

- `~/.nemoclaw/backups/chad-cutover-20261014T024213Z.tar.gz`: a full sandbox
  tar from 2026-10-14. It holds gbrain PGLite, `openclaw.json` and
  `identity/device.json`. It holds no LanceDB.
- `~/.nemoclaw/backups/pre-recover-20261213/pod-sandbox.tar`: the same layout,
  from 2026-12-13. It holds no LanceDB.
- No scheduled copy of any memory store is kept on the Mac.

## What runs today

| Backup | Schedule | Covers | Misses |
|---|---|---|---|
| `dev.nemoclaw.chad-backup` (launchd, `scripts/openwebui/chad-backup-cron.sh` → in-pod `chad-backup-to-github`) to private repo `tantodefi/chad-state` | Every 6 h (`StartInterval 21600`). Last run 2026-12-16T15:06Z, ok. | Workspace, queue, cron jobs, allowlist, runtime dirs, gbrain pages as markdown (skipped when unchanged) | LanceDB. gbrain DB-only data: links, timeline, facts, embeddings, config. gbrain's own `backup-status.json` says the git export "is not a full database backup". |
| Ad-hoc tarballs in `~/.nemoclaw/backups/` | Manual, before risky work | Whatever was in the pod at the time | Not scheduled, not tested, includes the device identity key |
| `chad-ops recover` → `chad-restore-from-github` | On wipe, through auto-recover | Restores the above from `chad-state` | Hides `gbrain import` errors, restores no LanceDB |

## Plan

### What to include

1. **LanceDB**: the whole `<dbPath>/` tree, including `_versions/`,
   `_transactions/` and `data/`. Also a small manifest: the row count and a
   SHA-256 over the sorted row ids, read through the plugin's own LanceDB
   library. The manifest lets a restore be checked without opening memory
   text.
2. **gbrain full DB**: once a week, a consistent copy of `brain.pglite/`, taken
   while `gbrain serve` is stopped, as `chad-backup-to-github` already does for
   its export. Use gbrain's native dump or backup command instead if 0.60 has
   one; check this before building. The existing 6-hourly markdown export
   stays.
3. **Not included, ever**: `credentials/`, `identity/`, `devices/`,
   `/sandbox/.nemoclaw/credentials.json`, `openclaw.json*`, `.env` files, and
   anything under `plugin-runtime*`. The job reads from an allowlist of paths
   and refuses to run if a path outside it shows up in the tar.

### Where backups go

- **Tier 1, the Mac**: `~/.nemoclaw/backups/memory/<UTC timestamp>/`, folder
  mode 0700, files mode 0600. The copy streams over
  `docker exec … kubectl exec … tar czf -` as the sandbox user, so nothing is
  staged in the pod.
- **Tier 2, off the Mac**: the same tarball encrypted with `age`, to a
  recipient whose private key stays on the Mac (Keychain or 1Password) and
  never enters the pod. It is pushed from the Mac by the host job to a new
  private repo, `tantodefi/chad-memory-backups`, as a release asset per day.
  - A separate repo keeps binary churn out of `chad-state`.
  - Release assets can be deleted for retention, which git history cannot do
    without a force push.
  - The GitHub token used is the Mac's, not the pod's.

### How often

| What | Tier 1 (Mac) | Tier 2 (encrypted, GitHub) |
|---|---|---|
| LanceDB | Hourly, skipped when the newest `_versions/` entry is unchanged | Daily |
| gbrain full DB | Weekly, in a quiet hour, never together with the 6-hourly export (each gbrain load uses about 740 MB of RAM and has caused an OOM before) | Weekly |

Both run as a new launchd job, `dev.nemoclaw.chad-memory-backup`. Like the
other Chad jobs, it ships in `scripts/openwebui/launchd/`.

### Retention

- Mac LanceDB: keep 48 hourly, 30 daily and 12 monthly copies.
- Mac gbrain full DB: keep 8 weekly copies.
- GitHub: keep 30 daily LanceDB assets, 12 weekly gbrain assets, and the
  first asset of each month for 12 months. Pruning goes by the asset's date in
  its name.

Every prune refuses to delete the newest copy that passed a restore test.

### Keeping secrets and personal data out

- **Path allowlist, not denylist**: the tar takes only the listed directories.
  The job lists the tar and fails if anything else is in it.
- **Encryption before leaving the Mac**: memories hold operators' personal
  text, and the `[operator x]` labels, so the plaintext never goes to GitHub.
- **Content scan**: before encrypting, run a secret scanner (`gitleaks` or the
  repo's existing pre-commit secret patterns) over a plaintext export of the
  LanceDB text. A hit is reported by file and rule only, with no matched text.
  It does not stop the backup, because the data is still the user's, but it
  flags the memory for review, since Chad may have captured a token.
- **Logs**: logs say only counts, sizes, hashes and timestamps, never memory
  text, operator names or emails.
- **Old tarballs**: the two existing full tarballs hold `identity/device.json`.
  Leave them on the Mac only, mode 0600, and do not upload them.

### Built

| Piece | File |
|---|---|
| Backup job: `tick`, `lancedb`, `gbrain`, `offsite`, `prune`, `status`, `restore-lancedb` | `scripts/chad-memory-backup.sh` |
| Count and id-hash manifest, no memory text | `scripts/chad-memory/lancedb-manifest.mts` |
| Hourly launchd job | `scripts/openwebui/launchd/dev.nemoclaw.chad-memory-backup.plist` |
| Staging restore test | `scripts/chad-memory-restore-test.sh` |
| `chad-ops memory-restore`, run in `recover` before `memory-register` | `scripts/chad-ops.sh` |
| `chad-ops doctor` warns when a backup is overdue | `scripts/chad-ops.sh` |
| Tests | `scripts/test_chad_memory_backup.sh`, in `run-chad-tests.sh` |

The manifest was checked against live on 2026-12-16 (read-only): it returned
`{"tables":1,"rows":0,…}` and printed no memory text. The gbrain cold copy
needs `flock`; the pod has it but this Mac does not, so its test runs only
where `flock` exists.

The Tier 2 restore needs the age private key. `chad-ops memory-restore` uses
Tier 1 only. `chad-memory-restore-test.sh --offsite` tests Tier 2.

### Turning it on

Each step changes something outside the repo, so each needs the owner's
go-ahead.

1. `brew install age`. Then `age-keygen`, with the private key stored in
   Keychain as `chad-memory-backup-age` and only the public `age1…` line
   written to `~/.nemoclaw/backups/memory/age-recipient.txt`. Keep a second
   copy of the key somewhere off the Mac: without it, the offsite copies
   cannot be read.
2. Create the private repo `tantodefi/chad-memory-backups`, with one commit so
   releases can be tagged.
3. Copy the plist to `~/Library/LaunchAgents/` and `launchctl load -w` it. Its
   first `tick` takes a LanceDB snapshot right away.
4. Run the restore test once in staging (`chad-staging.sh up`, the test, then
   `down`), when the Mac is otherwise quiet.

### Restore test (staging only, never live)

Run it monthly and after any change to the backup job or the memory plugin.

1. `scripts/chad-staging.sh up`: a fresh staging sandbox on gateway
   `nemoclaw-8088`, with live untouched. Its `down` prints "live unchanged".
2. Decrypt the newest Tier 2 asset on the Mac, which tests the off-Mac copy and
   the key, not just the Mac copy.
3. Stream the LanceDB tree into the staging sandbox's `dbPath` and run
   `memory-register`.
   - For a table from OpenClaw 2026.4, also run `openclaw doctor --fix` to
     upgrade it.
4. Check the restore:
   - The row count and the id hash match the manifest.
   - One recall in a new session returns a hit, judged by count only, without
     printing memory text. This check is not in `chad-memory-restore-test.sh`
     yet; do it by hand.
5. Load the gbrain copy into staging gbrain. Check that `gbrain stats` page and
   chunk counts match the manifest and that `gbrain doctor` passes.
6. `scripts/chad-staging.sh down`.
7. Record the result and the asset name in
   `~/.nemoclaw/backups/memory/restore-tests.log`. The retention prune reads
   this log.

### Related fixes (branch `chad/recover-reliability-20261216`)

1. `chad-restore-from-github`: stop hiding `gbrain import` stderr, and exit
   non-zero when the import fails, so recover reports it.
2. `chad-ops recover`: add a LanceDB restore step from Tier 1, falling back to
   Tier 2, before `memory-register`. Skip it if the table already has rows.
3. `chad-ops autorecover`: put a timeout on every ssh in the marker check. On
   2026-12-16 one run (started 02:04Z) stopped making progress after
   `chat-prune`, in an ssh inside the marker check. It then held the lock for
   more than 16 h, and launchd skipped every later run in the meantime.
4. `chat-prune`: fail when the brain listing fails, instead of printing "done".
5. `chad-ops doctor`: warn when the newest memory backup is more than 2 h old
   (LanceDB) or more than 8 days old (gbrain full).
