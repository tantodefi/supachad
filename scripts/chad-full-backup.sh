#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Full copy of the Chad sandbox to the Mac, and a restore test that never
# touches live data.
#
#   chad-full-backup.sh backup                 pod /sandbox + runtime bins + host state
#   chad-full-backup.sh restore-test [DIR]     unpack the newest (or DIR) into a scratch
#                                              folder, check it, delete the scratch copy
#   chad-full-backup.sh recovery-check         is every source a pod-wipe recovery needs present?
#   chad-full-backup.sh weekly                 backup, then restore-test it (launchd)
#   chad-full-backup.sh list
#
# The brain is not tarred live (PGLite may be mid-write): `backup` takes a cold
# gbrain and LanceDB snapshot with chad-memory-backup.sh and clones it into the
# backup folder, so each folder is self-contained. Backups hold credentials:
# they stay on the Mac, mode 700, and are never printed. Nothing is pruned here.
#
# Recovery after a pod wipe, in order (chad-ops recover runs 2-5 itself):
#   1. the repo at the commit in source-head.txt     scripts, wrappers, policies
#   2. chad-ops recover                              runtime bins, creds, crons, skills
#   3. chad-state (GitHub, 6-hourly)                 workspace + identities, no-clobber
#   4. chad-memory-backup.sh restore-lancedb         LanceDB if empty
#   5. gbrain import from chad-state, or the cold snapshot here
#   6. this backup                                   anything the above missed, by hand
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="${CHAD_FULL_BACKUP_ROOT:-$HOME/.nemoclaw/backups/full}"
MEM_ROOT="${CHAD_MEMORY_BACKUP_ROOT:-$HOME/.nemoclaw/backups/memory}"
KHOST="${CHAD_DOCKER_HOST:-openshell-cluster-nemoclaw}"
NS="${CHAD_K8S_NS:-openshell}"
POD="${CHAD_POD:-chad}"
SOURCE_DIR="${CHAD_SOURCE_DIR:-$HOME/.nemoclaw/source}"
# The installed copy in ~/.nemoclaw/ops-bin has no chad-memory-backup.sh next to
# it, so fall back to the checkout's.
MEMBK="${CHAD_MEMORY_BACKUP_SCRIPT:-$HERE/chad-memory-backup.sh}"
[ -n "${CHAD_MEMORY_BACKUP_SCRIPT:-}" ] || [ -f "$MEMBK" ] || MEMBK="$SOURCE_DIR/scripts/chad-memory-backup.sh"
LOG="$ROOT/restore-tests.log"
# Workspace files a working Chad needs (relative to the sandbox tar root).
REQUIRED_FILES="sandbox/.openclaw/openclaw.json sandbox/.openclaw/cron/jobs.json
sandbox/.openclaw/workspace/SOUL.md sandbox/.openclaw/workspace/IDENTITY.md
sandbox/.openclaw/workspace/USER.md sandbox/.openclaw/workspace/TOOLS.md
sandbox/.openclaw/workspace/MEMORY.md sandbox/.openclaw/workspace/AGENTS.md
sandbox/.nemoclaw/credentials.json sandbox/.openclaw-data/auto-actions.json"
REQUIRED_BINS="chad-email-check-cron chad-gbrain-dream chad-action-gate chad-spawn gbrain proton-tool"
HOST_FILES="credentials.json onboard-session.json sandboxes.json"

log() { echo "[full-backup] $*"; }
warn() { echo "[full-backup] ! $*" >&2; }
stamp() { date -u +%Y%m%dT%H%M%SZ; }
umask 077

kx() { docker exec "$KHOST" kubectl exec -n "$NS" "$POD" -- "$@" </dev/null; }

# tar_ok RC: GNU tar exits 1 for "file changed as we read it" on a live tree.
tar_ok() { [ "$1" = 0 ] || [ "$1" = 1 ]; }

sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

newest() { find "$1" -mindepth 1 -maxdepth 1 -type d -name '20*Z' 2>/dev/null | sort | tail -1; }

cmd_backup() {
  local ts dir rc snap lsnap n
  [ -f "$MEMBK" ] || {
    warn "chad-memory-backup.sh not found at $MEMBK: set CHAD_MEMORY_BACKUP_SCRIPT or CHAD_SOURCE_DIR"
    return 1
  }
  ts=$(stamp)
  dir="$ROOT/$ts.partial"
  mkdir -p "$dir" && chmod 700 "$ROOT" "$dir" || return 1
  log "backup $ts -> $dir"

  # 1. Cold brain copies first (the slow, consistency-sensitive part).
  bash "$MEMBK" gbrain >"$dir/memory-backup.log" 2>&1 || {
    warn "gbrain snapshot failed (see memory-backup.log)"
    mv "$dir" "$ROOT/$ts.failed"
    return 1
  }
  bash "$MEMBK" lancedb >>"$dir/memory-backup.log" 2>&1 || warn "lancedb snapshot step returned non-zero"
  snap=$(newest "$MEM_ROOT/gbrain")
  lsnap=$(newest "$MEM_ROOT/lancedb")
  mkdir -p "$dir/gbrain" "$dir/lancedb"
  cp -cR "$snap/." "$dir/gbrain/" 2>/dev/null || cp -R "$snap/." "$dir/gbrain/"
  [ -n "$lsnap" ] && { cp -cR "$lsnap/." "$dir/lancedb/" 2>/dev/null || cp -R "$lsnap/." "$dir/lancedb/"; }

  # 2. The sandbox home, without caches and the live brain (copied cold above).
  kx tar czf - -C / --exclude=sandbox/.npm --exclude=sandbox/.cache \
    --exclude=sandbox/.gbrain/brain.pglite --exclude='sandbox/.openclaw/agents/*/sessions/*.lock' \
    sandbox >"$dir/sandbox.tgz" 2>"$dir/sandbox.tar.err"
  rc=$?
  tar_ok "$rc" || {
    warn "sandbox tar failed rc=$rc"
    mv "$dir" "$ROOT/$ts.failed"
    return 1
  }
  # 3. What the image and chad-deploy put outside /sandbox (lost on a wipe).
  # The pod keeps plugin runtimes under /sandbox; the container image may add
  # /usr/local/lib/chad-plugins and gbrain's lib. Archive whichever exist.
  local extra
  # shellcheck disable=SC2016 # expands in the pod
  extra=$(kx sh -c 'for p in usr/local/lib/chad-plugins usr/local/lib/gbrain; do [ -e "/$p" ] && echo "$p"; done')
  # shellcheck disable=SC2086 # one path per word
  kx tar czf - -C / usr/local/bin $extra >"$dir/usr-local.tgz" 2>"$dir/usr-local.tar.err"
  rc=$?
  tar_ok "$rc" || {
    warn "usr/local tar failed rc=$rc"
    mv "$dir" "$ROOT/$ts.failed"
    return 1
  }
  # 4. Versions, crons, host state, repo commit.
  # shellcheck disable=SC2016 # expands in the pod
  kx sh -c 'echo "openclaw $(su sandbox -s /bin/sh -c "HOME=/sandbox openclaw --version" 2>/dev/null | tail -1)"; echo "gbrain $(su sandbox -s /bin/sh -c "HOME=/sandbox gbrain --version" 2>/dev/null | tail -1)"' >"$dir/versions.txt" 2>/dev/null
  ssh -o BatchMode=yes -o ConnectTimeout=20 openshell-chad 'timeout 120 openclaw cron list --json 2>/dev/null' >"$dir/crons.json" 2>/dev/null
  git -C "$SOURCE_DIR" rev-parse HEAD >"$dir/source-head.txt" 2>/dev/null
  mkdir -p "$dir/host/LaunchAgents"
  for n in $HOST_FILES; do [ -f "$HOME/.nemoclaw/$n" ] && cp -p "$HOME/.nemoclaw/$n" "$dir/host/"; done
  cp -p "$HOME"/Library/LaunchAgents/dev.nemoclaw.*.plist "$dir/host/LaunchAgents/" 2>/dev/null
  (cd "$dir" && COPYFILE_DISABLE=1 tar czf host.tgz host && rm -rf host)

  # 5. Checks, then the manifest.
  check_archives "$dir" || {
    mv "$dir" "$ROOT/$ts.failed"
    return 1
  }
  write_manifest "$dir" "$ts"
  mv "$dir" "$ROOT/$ts"
  log "ok: $ROOT/$ts ($(du -sh "$ROOT/$ts" | cut -f1))"
}

# check_archives DIR: every archive is valid gzip and holds what recovery needs.
check_archives() {
  local d="$1" f p missing=0 list
  for f in sandbox.tgz usr-local.tgz host.tgz gbrain/gbrain.tar.gz; do
    gzip -t "$d/$f" 2>/dev/null || {
      warn "$f is not a valid gzip"
      return 1
    }
  done
  list=$(mktemp)
  tar tzf "$d/sandbox.tgz" >"$list" 2>/dev/null
  for p in $REQUIRED_FILES; do
    grep -qxF "$p" "$list" || {
      warn "sandbox.tgz lacks $p"
      missing=1
    }
  done
  tar tzf "$d/usr-local.tgz" >"$list" 2>/dev/null
  for p in $REQUIRED_BINS; do
    grep -qxF "usr/local/bin/$p" "$list" || {
      warn "usr-local.tgz lacks bin/$p"
      missing=1
    }
  done
  rm -f "$list"
  [ "$missing" = 0 ]
}

write_manifest() {
  local d="$1" ts="$2"
  python3 - "$d" "$ts" <<'PY'
import hashlib, json, os, sys
d, ts = sys.argv[1], sys.argv[2]
def sha(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()
files = {}
for rel in ("sandbox.tgz", "usr-local.tgz", "host.tgz", "gbrain/gbrain.tar.gz"):
    p = os.path.join(d, rel)
    files[rel] = {"bytes": os.path.getsize(p), "sha256": sha(p)}
crons = 0
try:
    c = json.load(open(os.path.join(d, "crons.json")))
    crons = len(c.get("jobs", c) if isinstance(c, dict) else c)
except Exception:
    pass
g = json.load(open(os.path.join(d, "gbrain/manifest.json")))
m = {"created_at": ts, "files": files, "crons": crons, "gbrain_pages": g.get("pages"),
     "gbrain_snapshot": g.get("created_at"),
     "source_head": open(os.path.join(d, "source-head.txt")).read().strip() if os.path.exists(os.path.join(d, "source-head.txt")) else ""}
json.dump(m, open(os.path.join(d, "manifest.json"), "w"), indent=2, sort_keys=True)
PY
}

cmd_restore_test() {
  local d="${1:-}" scratch rc=0 ts
  [ -n "$d" ] || d=$(newest "$ROOT")
  [ -f "$d/manifest.json" ] || {
    warn "no complete backup to test (${d:-none})"
    return 1
  }
  ts=$(basename "$d")
  # Scratch lives under the backup root on the Mac. It is never the pod, never
  # ~/.nemoclaw itself, and it is removed on exit because it holds credentials.
  scratch=$(mktemp -d "$ROOT/.restore-test.XXXXXX") || return 1
  # shellcheck disable=SC2064 # expand now: $scratch is local
  trap "rm -rf '$scratch'" EXIT
  log "restore-test $ts -> scratch $(basename "$scratch")"
  python3 - "$d" <<'PY' || rc=1
import hashlib, json, os, sys
d = sys.argv[1]
m = json.load(open(os.path.join(d, "manifest.json")))
for rel, want in m["files"].items():
    h = hashlib.sha256()
    with open(os.path.join(d, rel), "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    if h.hexdigest() != want["sha256"]:
        print(f"[full-backup] ! {rel}: sha256 differs from the manifest"); sys.exit(1)
print(f"[full-backup] sha256 matches the manifest for {len(m['files'])} archives")
PY
  for a in sandbox.tgz usr-local.tgz host.tgz; do
    tar xzf "$d/$a" -C "$scratch" 2>/dev/null || {
      warn "could not unpack $a"
      rc=1
    }
  done
  mkdir -p "$scratch/brain" && tar xzf "$d/gbrain/gbrain.tar.gz" -C "$scratch/brain" 2>/dev/null || {
    warn "could not unpack the gbrain snapshot"
    rc=1
  }
  python3 - "$scratch" "$d" <<'PY' || rc=1
import json, os, sys
s, d = sys.argv[1], sys.argv[2]
m = json.load(open(os.path.join(d, "manifest.json")))
bad = []
def need(cond, what):
    if not cond: bad.append(what)
oc = json.load(open(f"{s}/sandbox/.openclaw/openclaw.json"))
need(oc.get("agents", {}).get("defaults", {}).get("model"), "openclaw.json has no default model")
need(oc.get("plugins", {}).get("slots", {}).get("memory"), "openclaw.json has no memory slot")
jobs = json.load(open(f"{s}/sandbox/.openclaw/cron/jobs.json"))
jobs = jobs.get("jobs", jobs) if isinstance(jobs, dict) else jobs
need(len(jobs) >= 1, "cron jobs.json is empty")
if m.get("crons"): need(len(jobs) == m["crons"], f"jobs.json has {len(jobs)} crons, live list had {m['crons']}")
for f in ("SOUL", "IDENTITY", "USER", "TOOLS", "MEMORY", "AGENTS"):
    p = f"{s}/sandbox/.openclaw/workspace/{f}.md"
    need(os.path.getsize(p) > 200, f"{f}.md is nearly empty")
json.load(open(f"{s}/sandbox/.nemoclaw/credentials.json"))  # parses; never printed
json.load(open(f"{s}/host/credentials.json"))
need(os.path.isdir(f"{s}/brain/brain.pglite"), "gbrain snapshot has no brain.pglite")
notes = sum(len(fs) for _, _, fs in os.walk(f"{s}/sandbox/.openclaw/workspace/memory"))
bins = len(os.listdir(f"{s}/usr/local/bin"))
need(bins >= 20, f"only {bins} runtime bins")
plists = len(os.listdir(f"{s}/host/LaunchAgents"))
print(f"[full-backup] openclaw.json ok, {len(jobs)} crons, 6 persona files, {notes} memory notes, "
      f"{bins} runtime bins, {plists} launchd jobs, gbrain snapshot {m.get('gbrain_pages')} pages")
for b in bad: print(f"[full-backup] ! {b}")
sys.exit(1 if bad else 0)
PY
  mkdir -p "$ROOT"
  if [ "$rc" = 0 ]; then
    echo "$(date -u +%FT%TZ) full pass $ts" >>"$LOG"
    log "restore-test pass ($ts)"
  else
    echo "$(date -u +%FT%TZ) full fail $ts" >>"$LOG"
    warn "restore-test FAIL ($ts)"
  fi
  return "$rc"
}

# recovery-check: can a wiped pod be rebuilt from what exists right now?
cmd_recovery_check() {
  local bad=0 d age
  ok() { echo "  ✓ $*"; }
  no() {
    echo "  ✗ $*"
    bad=1
  }
  git -C "$SOURCE_DIR" diff --quiet HEAD 2>/dev/null && ok "source checkout clean at $(git -C "$SOURCE_DIR" rev-parse --short HEAD)" \
    || no "source checkout has uncommitted changes: a rebuild from the repo would differ"
  [ -f "$HOME/.nemoclaw/credentials.json" ] && ok "host credentials present" || no "host credentials missing"
  d=$(newest "$ROOT")
  if [ -n "$d" ]; then
    age=$((($(date +%s) - $(stat -f %m "$d")) / 3600))
    [ "$age" -le 192 ] && ok "full backup $(basename "$d") (${age} h old)" || no "newest full backup is ${age} h old"
  else
    no "no full backup yet"
  fi
  grep -q " full pass $(basename "${d:-none}")\$" "$LOG" 2>/dev/null && ok "that backup passed a restore test" \
    || no "newest full backup has no passing restore test"
  bash "$MEMBK" status >/dev/null 2>&1 && ok "memory backups fresh (chad-memory-backup status)" \
    || no "memory backups overdue (chad-memory-backup status)"
  [ -n "$(ls "$HOME/.nemoclaw/cache/runtime-bins" 2>/dev/null)" ] && ok "runtime-bins cache present" || no "runtime-bins cache empty"
  [ "$bad" = 0 ]
}

cmd_list() {
  local d
  for d in "$ROOT"/20*Z; do
    [ -d "$d" ] || continue
    printf '%s %s %s\n' "$(basename "$d")" "$(du -sh "$d" | cut -f1)" \
      "$(grep " $(basename "$d")\$" "$LOG" 2>/dev/null | tail -1 | cut -d' ' -f3)"
  done
}

case "${1:-}" in
  backup) cmd_backup ;;
  restore-test) cmd_restore_test "${2:-}" ;;
  weekly) cmd_backup && cmd_restore_test ;;
  recovery-check) cmd_recovery_check ;;
  list) cmd_list ;;
  *)
    sed -n '5,14p' "$0"
    exit 2
    ;;
esac
