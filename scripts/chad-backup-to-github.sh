#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-backup-to-github.sh — Runs inside Chad's sandbox.
#
# Pushes /sandbox/.openclaw/workspace/ to the CHAD_STATE_REPO GitHub repo
# (default: tantodefi/chad-state, branch main). Invoked by the
# workspace-backup cron every 6 hours.
#
# Requires:
#   - gh CLI installed at /usr/bin/gh (comes from github-tools policy)
#   - GITHUB_TOKEN in /sandbox/.nemoclaw/credentials.json (deployed by
#     chad-setup.sh) OR already authenticated via `gh auth login`
#   - Target repo exists. Create it once from the host with:
#       gh repo create tantodefi/chad-state --private \
#         --description "Chad workspace state backups"
#
# Exits:
#   0 — all files uploaded successfully (or nothing to do)
#   1 — any file failed to upload, or prerequisites missing

set -euo pipefail

REPO="${CHAD_STATE_REPO:-tantodefi/chad-state}"
BRANCH="${CHAD_STATE_BRANCH:-main}"
WORKSPACE="${CHAD_WORKSPACE:-/sandbox/.openclaw/workspace}"
OPENCLAW_DATA="${CHAD_OPENCLAW_DATA:-/sandbox/.openclaw-data}"
CREDS="${CHAD_CREDENTIALS:-/sandbox/.nemoclaw/credentials.json}"

log() { echo "[backup] $*"; }
warn() { echo "[backup] $*" >&2; }

# Load GITHUB_TOKEN from credentials if not already in the environment.
# gh CLI reads GITHUB_TOKEN automatically.
if [ -z "${GITHUB_TOKEN:-}" ] && [ -f "$CREDS" ]; then
  GITHUB_TOKEN="$(python3 -c "
import json
try:
    print(json.load(open('$CREDS')).get('GITHUB_TOKEN', ''))
except Exception:
    pass
" 2>/dev/null || echo "")"
  [ -n "$GITHUB_TOKEN" ] && export GITHUB_TOKEN
fi

if ! command -v gh >/dev/null 2>&1; then
  warn "gh not found — cannot back up"
  exit 1
fi

if [ ! -d "$WORKSPACE" ]; then
  log "No workspace at $WORKSPACE — nothing to back up"
  exit 0
fi

# One backup at a time. On 2026-11-03 the re-registered in-pod cron run
# (00:03Z) overlapped the host launchd run (23:40Z); together they spent the
# token's whole 5000/h core quota, which Chad's other gh use shares.
LOCK_FILE="${CHAD_BACKUP_LOCK:-/tmp/chad-backup-to-github.lock}"
if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    log "Another backup is already running — skipped"
    exit 0
  fi
fi

log "Pushing workspace → ${REPO}@${BRANCH}"

count=0
skipped=0
errors=0
rate_limited=0
ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# Remote blob shas for the whole branch, fetched in ONE call (git trees API,
# recursive). push_file used to GET contents/<path> per file to learn its sha:
# ~4300 GETs per run at 2.5k brain pages, which hit the 5000/h limit as soon as
# a second run or a large ingest landed. With this map only changed files cost
# API calls. Falls back to the per-file GET if the tree is unavailable or
# truncated.
declare -A REMOTE_SHA=()
remote_tree_ok=0
if tree_tsv="$(gh api "repos/${REPO}/git/trees/${BRANCH}?recursive=1" \
  --jq 'if .truncated then error("truncated") else (.tree[] | select(.type == "blob") | "\(.sha)\t\(.path)") end' 2>/dev/null)"; then
  while IFS=$'\t' read -r blob_sha blob_path; do
    [ -n "$blob_path" ] && REMOTE_SHA["$blob_path"]="$blob_sha"
  done <<<"$tree_tsv"
  remote_tree_ok=1
  log "Remote tree: ${#REMOTE_SHA[@]} files"
else
  log "Remote tree unavailable — falling back to per-file sha lookups"
fi
unset tree_tsv

# GitHub computes blob sha as: sha1("blob <size>\0<content>"). We replicate
# that locally so we can skip files whose remote sha already matches the
# on-disk contents. Saves ~480 GH API PUTs/day (24 runs × ~20 files).
local_blob_sha() {
  local src="$1"
  local size
  size="$(wc -c <"$src" | tr -d ' ')"
  {
    printf 'blob %s\0' "$size"
    cat "$src"
  } \
    | { sha1sum 2>/dev/null || shasum -a 1; } | awk '{print $1}'
}

# True when a persona file is still OpenClaw's untouched template. OpenClaw
# writes these into any workspace that lacks them, minus the front matter.
# HEARTBEAT.md is not a persona file: its stock copy is how heartbeats are off.
TEMPLATES="${CHAD_OPENCLAW_TEMPLATES:-/usr/local/lib/node_modules/openclaw/docs/reference/templates}"
is_stock_persona() {
  local src="$1" name="${1##*/}"
  case "$name" in SOUL.md | IDENTITY.md | USER.md | TOOLS.md | AGENTS.md) ;; *) return 1 ;; esac
  [ -r "$TEMPLATES/$name" ] || return 1
  [ "$(awk 'NR==1 && /^---/ {f=1; next} f && /^---/ {f=0; next} !f && (seen || NF) {seen=1; print}' "$TEMPLATES/$name")" = "$(cat "$src")" ]
}

push_file() {
  local src="$1"
  local dst="$2"

  # Once GitHub says the quota is gone, every further call fails the same way.
  # Count the rest as errors (so the run exits non-zero and the brain stamp is
  # not written) without spending more requests.
  if [ "$rate_limited" -eq 1 ]; then
    errors=$((errors + 1))
    return 0
  fi

  # Current remote sha (empty string if file doesn't exist yet). From the
  # one-shot tree map when we have it; a path missing from a complete tree is
  # a new file.
  local sha
  if [ "$remote_tree_ok" -eq 1 ]; then
    sha="${REMOTE_SHA[$dst]:-}"
  else
    sha="$(gh api "repos/${REPO}/contents/${dst}?ref=${BRANCH}" \
      --jq '.sha' 2>/dev/null || echo "")"
  fi

  # Diff check: skip the PUT entirely if the remote blob sha already
  # matches the local file. GitHub returns 422 "sha wasn't supplied" or
  # similar for no-op updates, and even successful no-op PUTs count
  # against our rate limit.
  if [ -n "$sha" ]; then
    local local_sha
    local_sha="$(local_blob_sha "$src" 2>/dev/null || echo "")"
    if [ -n "$local_sha" ] && [ "$local_sha" = "$sha" ]; then
      skipped=$((skipped + 1))
      log "  skip: ${dst} (unchanged)"
      return 0
    fi
  fi

  # Build the request body via python3 → tempfile, then `gh api --input`.
  #
  # The previous approach (-f "content=$base64") passed the entire base64
  # payload through execve argv, which hit Linux ARG_MAX (~128KB) for any
  # source file larger than ~95KB raw (base64 inflates ~33%). Symptom was a
  # silent `gh: Argument list too long` exit, surfaced as `[backup] fail:`
  # on the day's longest workspace/memory/*.md and on agents/main/sessions/
  # *.json. Using --input <tempfile> reads the body off disk and bypasses
  # argv entirely.
  #
  # Two attempts. A transient failure of the sha GET above leaves sha empty,
  # and a PUT without sha on an existing file is a 422; a concurrent writer
  # gives a 409. Both looked like random 1-3 `fail:` lines per run
  # (2026-10-15), so refetch the sha and retry once, and log GitHub's reason.
  local body_file attempt err
  body_file="$(mktemp /tmp/chad-backup-body-XXXXXX)"
  for attempt in 1 2; do
    if [ "$attempt" -eq 2 ]; then
      sleep 2
      sha="$(gh api "repos/${REPO}/contents/${dst}?ref=${BRANCH}" \
        --jq '.sha' 2>/dev/null || echo "")"
    fi
    if ! SRC="$src" MSG="chore(backup): workspace snapshot ${ts}" \
      BR="$BRANCH" SHA="$sha" \
      python3 -c '
import base64, json, os
with open(os.environ["SRC"], "rb") as fh:
    content = base64.b64encode(fh.read()).decode("ascii")
body = {"message": os.environ["MSG"], "content": content, "branch": os.environ["BR"]}
if os.environ.get("SHA"):
    body["sha"] = os.environ["SHA"]
import sys; json.dump(body, sys.stdout)
' >"$body_file" 2>/dev/null; then
      rm -f "$body_file"
      errors=$((errors + 1))
      warn "  fail: ${dst} (body-build failed)"
      return 0
    fi

    if err="$(gh api "repos/${REPO}/contents/${dst}" \
      --method PUT --input "$body_file" 2>&1 >/dev/null)"; then
      count=$((count + 1))
      if [ "$attempt" -eq 2 ]; then log "  ok: ${dst} (retry)"; else log "  ok: ${dst}"; fi
      rm -f "$body_file"
      return 0
    fi
    if printf '%s' "$err" | grep -qi 'rate limit'; then
      break
    fi
  done
  errors=$((errors + 1))
  warn "  fail: ${dst} ($(printf '%s' "$err" | tr '\n' ' ' | cut -c1-160))"
  rm -f "$body_file"
  if printf '%s' "$err" | grep -qi 'rate limit'; then
    rate_limited=1
    warn "GitHub API rate limit hit — skipping the remaining files this run"
  fi
}

# Sectioned manifest at /usr/local/share/chad/chad-workspace-files.txt
# (deployed by chad-setup.sh from scripts/chad-workspace-files.txt — same
# file the host-side backup-workspace.sh reads).
#
# Sections:
#   [workspace]    files under $WORKSPACE        → repo path workspace/<rel>
#   [runtime]      files under $OPENCLAW_DATA    → repo path <rel> (preserves dir prefix)
#   [runtime-dirs] dirs  under $OPENCLAW_DATA    → recursive, repo path <rel>
#   [exclude]      documentation only, never backed up
#
# Forward-compatible: unknown sections are skipped silently.
WORKSPACE_FILES_LIST="${CHAD_WORKSPACE_FILES_LIST:-/usr/local/share/chad/chad-workspace-files.txt}"
WORKSPACE_FILES=()
RUNTIME_FILES=()
RUNTIME_DIRS=()
if [ -r "$WORKSPACE_FILES_LIST" ]; then
  current_section=""
  while IFS= read -r line; do
    # Strip comments and whitespace.
    line="${line%%#*}"
    line="${line//[$'\t\r\n']/}"
    line="${line## }"
    line="${line%% }"
    [ -z "$line" ] && continue
    if [[ "$line" =~ ^\[(.+)\]$ ]]; then
      current_section="${BASH_REMATCH[1]}"
      continue
    fi
    case "$current_section" in
      workspace) WORKSPACE_FILES+=("$line") ;;
      runtime) RUNTIME_FILES+=("$line") ;;
      runtime-dirs) RUNTIME_DIRS+=("${line%/}") ;;
      exclude | "") : ;;
      *) : ;; # unknown section — forward-compat skip
    esac
  done <"$WORKSPACE_FILES_LIST"
fi
# Defaults if manifest is missing or empty (older deployments).
if [ "${#WORKSPACE_FILES[@]}" -eq 0 ]; then
  WORKSPACE_FILES=(SOUL.md USER.md IDENTITY.md AGENTS.md MEMORY.md HEARTBEAT.md TOOLS.md EMAIL-POLICY.md)
fi
if [ "${#RUNTIME_FILES[@]}" -eq 0 ]; then
  RUNTIME_FILES=(queue/tasks.jsonl queue/budget.json)
fi

# [workspace] — push under workspace/<file>
for f in "${WORKSPACE_FILES[@]}"; do
  if [ -f "${WORKSPACE}/${f}" ]; then
    # A wiped or rolled-back workspace holds stock files. Pushing them replaces
    # the only copy a recovery restores from (2026-10-01 and 2026-12-18).
    if is_stock_persona "${WORKSPACE}/${f}"; then
      warn "  kept: workspace/${f} (live copy is OpenClaw's stock template, not pushed)"
      continue
    fi
    push_file "${WORKSPACE}/${f}" "workspace/${f}"
  fi
done

# Memory directory (recursive). Always backed up, not listed in manifest.
if [ -d "${WORKSPACE}/memory" ]; then
  while IFS= read -r -d '' file; do
    rel="${file#"${WORKSPACE}"/}"
    push_file "$file" "workspace/${rel}"
  done < <(find "${WORKSPACE}/memory" -type f -print0)
fi

# [runtime] — push individual files under $OPENCLAW_DATA. Repo path keeps the
# relative dir prefix (e.g. cron/jobs.json → cron/jobs.json) so the restore
# script can mirror the structure.
for f in "${RUNTIME_FILES[@]}"; do
  if [ -f "${OPENCLAW_DATA}/${f}" ]; then
    push_file "${OPENCLAW_DATA}/${f}" "${f}"
  fi
done

# [runtime-dirs] — recursively push directories under $OPENCLAW_DATA.
for d in "${RUNTIME_DIRS[@]}"; do
  src_dir="${OPENCLAW_DATA}/${d}"
  if [ -d "$src_dir" ]; then
    while IFS= read -r -d '' file; do
      rel="${file#"${OPENCLAW_DATA}"/}"
      push_file "$file" "${rel}"
    done < <(find "$src_dir" -type f -print0)
  fi
done

# GBrain export — export all pages as markdown and push to brain/ in the state repo.
# gbrain export writes one .md file per page; we push each via push_file (sha-checked,
# so subsequent runs skip unchanged pages). The serve process holds the PGLite lock, so
# we stop it briefly, export, then restart it.
GBRAIN_DATA="${GBRAIN_DATA:-/sandbox/.gbrain}"
GBRAIN_SERVE_PID="$(pgrep -f '^[^ ]*gbrain-bin .*serve' | head -1 || true)"
# Every gbrain command loads the whole PGLite database (~740 MB RSS at 2.5k
# pages); one such export tipped the 8 GB Docker VM into the OOM that wiped the
# pod on 2026-10-19. The brain only changes when something writes to it (dream,
# ingest, distill), so skip the export when no table file is newer than the
# last successful export. Checked with find: no PGLite load.
# Only base/ (table data) and config.json count: global/pg_control, pg_wal,
# pg_xact etc. are rewritten every time anything merely opens the database, so
# including them meant the skip never fired (2026-11-07: base/ unchanged for
# 12 h, pg_control touched by every open). A write still in WAL reaches base/ at
# the next checkpoint and is exported on the following run.
BRAIN_STAMP="${OPENCLAW_DATA}/state/brain-export.stamp"

# Remove brain/*.md files whose page no longer exists in gbrain. Without this,
# deleted pages stay in the backup forever and come back on a restore
# (2026-11-03: 4419 brain files in chad-state vs 2484 live pages). One commit
# via the git data API (tree with sha:null entries): 3-4 calls however many
# files go. Guards against a partial or empty export wiping the backup: needs
# the full remote tree, >= 1000 exported pages, and never removes more than
# half the remote brain files in one run. CHAD_BACKUP_PRUNE=0 disables it.
prune_brain() {
  local export_dir="$1" pages="$2"
  [ "${CHAD_BACKUP_PRUNE:-1}" = "1" ] || return 0
  [ "$remote_tree_ok" -eq 1 ] && [ "$rate_limited" -eq 0 ] || return 0
  if [ "$pages" -lt 1000 ]; then
    warn "Brain prune skipped: only ${pages} pages exported"
    return 0
  fi
  local -A live=()
  local f p
  while IFS= read -r -d '' f; do
    live["brain/${f#"${export_dir}"/}"]=1
  done < <(find "$export_dir" -name '*.md' -print0)
  local -a stale=()
  local remote_brain=0
  for p in "${!REMOTE_SHA[@]}"; do
    case "$p" in brain/*.md) ;; *) continue ;; esac
    remote_brain=$((remote_brain + 1))
    [ -n "${live[$p]:-}" ] || stale+=("$p")
  done
  [ "${#stale[@]}" -gt 0 ] || return 0
  if [ $((${#stale[@]} * 2)) -gt "$remote_brain" ]; then
    warn "Brain prune skipped: ${#stale[@]} of ${remote_brain} remote files would go (> half)"
    return 0
  fi
  local body head_sha base_tree new_tree new_commit
  body="$(mktemp)"
  if head_sha="$(gh api "repos/${REPO}/git/ref/heads/${BRANCH}" --jq '.object.sha')" \
    && base_tree="$(gh api "repos/${REPO}/git/commits/${head_sha}" --jq '.tree.sha')" \
    && printf '%s\n' "${stale[@]}" | python3 -c '
import json, sys
paths = [l.rstrip("\n") for l in sys.stdin if l.strip()]
print(json.dumps({"base_tree": sys.argv[1],
  "tree": [{"path": p, "mode": "100644", "type": "blob", "sha": None} for p in paths]}))
' "$base_tree" >"$body" \
    && new_tree="$(gh api -X POST "repos/${REPO}/git/trees" --input "$body" --jq '.sha')" \
    && new_commit="$(gh api -X POST "repos/${REPO}/git/commits" \
      -f message="backup: prune ${#stale[@]} deleted brain pages @ ${ts}" \
      -f tree="$new_tree" -f "parents[]=$head_sha" --jq '.sha')" \
    && gh api -X PATCH "repos/${REPO}/git/refs/heads/${BRANCH}" -f sha="$new_commit" >/dev/null; then
    log "Brain prune: removed ${#stale[@]} deleted pages"
  else
    warn "Brain prune failed — retried next run"
  fi
  rm -f "$body"
}

brain_changed=1
if [ -f "$BRAIN_STAMP" ] && [ -z "$(find "$GBRAIN_DATA" -newer "$BRAIN_STAMP" -type f \( -path '*/base/*' -o -name config.json \) -print -quit 2>/dev/null)" ]; then
  brain_changed=0
  log "Brain unchanged since last export — skipped"
fi
if [ "$brain_changed" -eq 1 ] && command -v gbrain >/dev/null 2>&1 && [ -d "$GBRAIN_DATA" ]; then
  # gbrain >= 0.60's export walks the destination from "/" (open("/",
  # O_DIRECTORY) per component), which OpenShell's Landlock denies inside the
  # sandbox (EACCES, "Native export begin failed (OS error 13)"). The host cron
  # (scripts/openwebui/chad-backup-cron.sh) therefore pre-exports via kubectl
  # exec as the sandbox user — outside Landlock — into $BRAIN_PREEXPORT and
  # writes .preexport-ok. Use it when that marker is newer than every brain
  # data file; otherwise fall back to exporting here (works on gbrain 0.14).
  BRAIN_PREEXPORT="${CHAD_BRAIN_PREEXPORT:-/sandbox/.gbrain-export-backup}"
  brain_export_dir=""
  if [ -f "$BRAIN_PREEXPORT/.preexport-ok" ] \
    && [ -z "$(find "$GBRAIN_DATA" -newer "$BRAIN_PREEXPORT/.preexport-ok" -type f \( -path '*/base/*' -o -name config.json \) -print -quit 2>/dev/null)" ]; then
    brain_export_dir="$BRAIN_PREEXPORT"
    log "Brain export: using host pre-export"
  fi
  [ -n "$brain_export_dir" ] || brain_export_dir="$(mktemp -d /tmp/brain-export-XXXXXX)"
  errors_before=$errors
  if [ -n "$GBRAIN_SERVE_PID" ]; then
    kill "$GBRAIN_SERVE_PID" 2>/dev/null
    # give the process a moment to release the lock
    for _ in 1 2 3 4 5; do
      kill -0 "$GBRAIN_SERVE_PID" 2>/dev/null || break
      sleep 1
    done
  fi
  if [ "$brain_export_dir" = "$BRAIN_PREEXPORT" ] || HOME=/sandbox gbrain export --dir "$brain_export_dir" 2>/dev/null; then
    page_count="$(find "$brain_export_dir" -name '*.md' | wc -l | tr -d ' ')"
    log "Brain export: $page_count pages"
    if [ "$page_count" -gt 0 ]; then
      while IFS= read -r -d '' md_file; do
        rel="${md_file#"${brain_export_dir}"/}"
        push_file "$md_file" "brain/${rel}"
      done < <(find "$brain_export_dir" -name '*.md' -print0)
    fi
    if [ "$errors" -eq "$errors_before" ]; then
      prune_brain "$brain_export_dir" "$page_count"
    fi
    # Stamp only a clean run, after the export (which itself touches the
    # database files), so a failed push is retried next time.
    if [ "$errors" -eq "$errors_before" ]; then
      mkdir -p "$(dirname "$BRAIN_STAMP")" && touch "$BRAIN_STAMP"
    fi
  else
    warn "Brain export failed — skipped"
  fi
  rm -rf "$brain_export_dir"
  # Restart gbrain serve
  if [ -n "$GBRAIN_SERVE_PID" ]; then
    HOME=/sandbox nohup gbrain serve >/dev/null 2>&1 &
    log "gbrain serve restarted (PID $!)"
  fi
fi

# Ensure chad-shim is running (open-webui's `chad` model uses it). The backup
# script doesn't touch the shim itself, but this is the once-per-day cron pulse
# that runs reliably even if the sandbox was idle, so it's a convenient place
# to self-heal a crashed shim. Prefer the sandbox-writable copy so patches
# applied without a full chad-setup.sh re-deploy still take effect.
if ! pgrep -f chad-shim.py >/dev/null 2>&1; then
  if [ -x "${OPENCLAW_DATA}/bin/chad-shim.py" ]; then
    HOME=/sandbox nohup "${OPENCLAW_DATA}/bin/chad-shim.py" >/tmp/chad-shim.log 2>&1 &
    log "chad-shim started (sandbox copy)"
  elif [ -x /usr/local/bin/chad-shim.py ]; then
    HOME=/sandbox nohup /usr/local/bin/chad-shim.py >/tmp/chad-shim.log 2>&1 &
    log "chad-shim started (image copy)"
  fi
fi

log "Pushed ${count} files, skipped ${skipped} unchanged, ${errors} errors$([ "$rate_limited" -eq 1 ] && echo ' (stopped at GitHub rate limit)')"
[ "$errors" -eq 0 ]
