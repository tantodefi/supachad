#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Daily: copy Chad's backups from the Mac to the external drive, encrypted, then
# apply retention on both. Installed by hand as
# ~/.config/storage-maint/bin/expansion-backup.sh (launchd dev.local.expansion-backup).
#
#   chad-expansion-backup.sh            run
#   chad-expansion-backup.sh --dry-run  list what would happen; changes nothing
#
# In order:
#   1. webui.db: one consistent copy a day into ~/.nemoclaw/backups/webui. Runs
#      even when the drive is unplugged.
#   2. Every snapshot in memory/gbrain, memory/lancedb, full and webui that is
#      not on the drive yet is tarred, age-encrypted, decrypted again and its
#      entries counted. Only then does it get its final name on the drive.
#   3. Pre-change backups older than $ADHOC_DAYS days, and webui.db.bak* files
#      older than $WEBUI_BAK_DAYS days (never the newest $KEEP_WEBUI_BAK), move
#      to the drive the same way. Kept there forever.
#   4. Mac retention.
#        full:  newest $KEEP_FULL_MAC, plus the newest that passed a restore
#               test. An older one goes only if it is on the drive and a newer
#               one passed its restore test.
#        webui: $KEEP_WEBUI_DAILY daily and $KEEP_WEBUI_WEEKLY weekly; an older
#               one goes only if it is on the drive.
#        full/*.failed older than $FAILED_DAYS days.
#      memory/ is pruned by chad-memory-backup.sh, not here.
#   5. Drive retention: full keeps the newest $KEEP_DRIVE_FULL plus one a week and
#      one a month; gbrain, lancedb and webui by count.
#
# The drive is exFAT (no Unix permissions), so nothing goes there unencrypted.
# The private key leaves Keychain only into a mode-600 temp file, removed on exit.
# A drive that is not mounted means nothing is copied, moved or deleted.
set -uo pipefail
umask 077 # backups hold credentials and chats

NEMO="${CHAD_NEMOCLAW_HOME:-$HOME/.nemoclaw}"
DRIVE="${EXPANSION_DRIVE:-/Volumes/Expansion}"
DEST="${EXPANSION_CHAD_DEST:-$DRIVE/chad-backups}"
ADHOC_DEST="${EXPANSION_ADHOC_DEST:-$DRIVE/chad-archive}"
SRC="${CHAD_BACKUP_ROOT:-$NEMO/backups}"
WEBUI_DATA="${CHAD_WEBUI_DATA:-$NEMO/openwebui/data}"
WEBUI_CONTAINER="${CHAD_WEBUI_CONTAINER:-nemoclaw-openwebui}"
RECIPIENT_FILE="${CHAD_AGE_RECIPIENT:-$SRC/memory/age-recipient.txt}"
KEYCHAIN_ITEM="${CHAD_AGE_KEYCHAIN_ITEM:-chad-memory-backup-age}"
MOUNT_CMD="${EXPANSION_MOUNT_CMD:-/sbin/mount}"
TEST_LOG="$SRC/full/restore-tests.log"

ADHOC_DAYS="${ADHOC_DAYS:-14}"
FAILED_DAYS="${FAILED_DAYS:-14}"
WEBUI_BAK_DAYS="${WEBUI_BAK_DAYS:-30}"
KEEP_WEBUI_BAK="${KEEP_WEBUI_BAK:-3}"
KEEP_FULL_MAC="${KEEP_FULL_MAC:-2}"
KEEP_WEBUI_DAILY="${KEEP_WEBUI_DAILY:-7}"
KEEP_WEBUI_WEEKLY="${KEEP_WEBUI_WEEKLY:-4}"
KEEP_DRIVE_FULL="${KEEP_DRIVE_FULL:-12}"
KEEP_DRIVE_FULL_WEEKLY="${KEEP_DRIVE_FULL_WEEKLY:-12}"
KEEP_DRIVE_FULL_MONTHLY="${KEEP_DRIVE_FULL_MONTHLY:-12}"
KEEP_DRIVE_GBRAIN="${KEEP_DRIVE_GBRAIN:-30}"
KEEP_DRIVE_LANCEDB="${KEEP_DRIVE_LANCEDB:-60}"
KEEP_DRIVE_WEBUI="${KEEP_DRIVE_WEBUI:-30}"
KEEP_DIRS=" memory full webui openshell-bin "

DRY=""
case "${1:-}" in
  "") ;;
  --dry-run) DRY=1 ;;
  *)
    echo "usage: $(basename "$0") [--dry-run]" >&2
    exit 2
    ;;
esac

fails=0 copied=0 moved=0 pruned=0 mac_kb=0 drive_kb=0
planned=$'\n' # drive files a dry run would have written
KEY=""
trap '[ -z "$KEY" ] || rm -f "$KEY"' EXIT

log() { echo "[$(date -u +%FT%TZ)] ${DRY:+dry-run: }$*"; }
notify() {
  [ -n "$DRY" ] || osascript -e "display notification \"$*\" with title \"Expansion backup\"" >/dev/null 2>&1 || true
}
die() {
  log "FAILED: $*"
  notify "$*"
  exit 1
}
size_kb() { du -sk "$@" 2>/dev/null | awk '{s+=$1} END {print s+0}'; }
mb() { awk -v k="$1" 'BEGIN {printf "%.1f MB", k/1024}'; }
older_than() { [ -n "$(find "$1" -maxdepth 0 -mtime +"$2" 2>/dev/null)" ]; }
on_drive() {
  [ -f "$1" ] && return 0
  case "$planned" in *$'\n'"$1"$'\n'*) return 0 ;; esac
  return 1
}
has_line() {
  case $'\n'"$1"$'\n' in *$'\n'"$2"$'\n'*) return 0 ;; esac
  return 1
}

# The only place anything is deleted outside a temp file this run made.
# remove mac|drive REASON PATH...
remove() {
  local side="$1" why="$2" kb
  shift 2
  kb=$(size_kb "$@")
  if [ -n "$DRY" ]; then
    log "would delete [$side] $* ($(mb "$kb")): $why"
  else
    rm -rf "$@" || {
      fails=$((fails + 1))
      log "delete failed: $*"
      return 1
    }
    log "deleted [$side] $* ($(mb "$kb")): $why"
  fi
  if [ "$side" = mac ]; then mac_kb=$((mac_kb + kb)); else drive_kb=$((drive_kb + kb)); fi
}

# archive OUT PATH...: encrypt, verify by decrypting; 0 only if verified. All
# paths share one parent folder.
archive() {
  local out="$1" tmp="$1.partial" dir n m p
  local names=()
  shift
  if [ -n "$DRY" ]; then
    planned="$planned$out"$'\n'
    return 0
  fi
  dir=$(dirname "$1")
  for p in "$@"; do names+=("$(basename "$p")"); done
  n=$(find "$@" | wc -l | tr -d ' ')
  mkdir -p "$(dirname "$out")"
  if ! COPYFILE_DISABLE=1 tar cf - -C "$dir" "${names[@]}" | age -r "$RECIPIENT" -o "$tmp"; then
    rm -f "$tmp"
    log "encrypt failed: $*"
    return 1
  fi
  m=$(age -d -i "$KEY" "$tmp" | tar tf - 2>/dev/null | sed 's#/$##' | sort -u | wc -l | tr -d ' ')
  if [ "$m" != "$n" ]; then
    rm -f "$tmp"
    log "verify failed: $* ($n entries, archive has $m)"
    return 1
  fi
  mv "$tmp" "$out"
}

# move_out OUT REASON PATH...: archive to the drive, then delete the Mac copy.
move_out() {
  local out="$1" why="$2"
  shift 2
  if on_drive "$out"; then
    log "skip $1: $out already exists (left on the Mac)"
    return 0
  fi
  if archive "$out" "$@"; then
    [ -z "$DRY" ] || log "would move $* ($(mb "$(size_kb "$@")")) -> $out"
    remove mac "$why; verified copy at $out" "$@" && moved=$((moved + 1))
  else
    fails=$((fails + 1))
  fi
}

# Names (20YYMMDDTHHMMSSZ) to keep, from stdin: newest $1, then the newest of
# each of the last $2 days, $3 ISO weeks and $4 months that have one.
keep_set() {
  python3 -c '
import datetime, sys
newest, d, w, m = (int(x) for x in sys.argv[1:5])
names = sorted({l.strip() for l in sys.stdin if l.strip()}, reverse=True)
keep = set(names[:newest])
day = lambda n: n[:8]
week = lambda n: datetime.date(int(n[:4]), int(n[4:6]), int(n[6:8])).isocalendar()[:2]
month = lambda n: n[:6]
for limit, key in ((d, day), (w, week), (m, month)):
    seen = set()
    for n in names:
        if key(n) not in seen and len(seen) < limit:
            seen.add(key(n)); keep.add(n)
print("\n".join(sorted(keep)))' "$@"
}
snapshots() { find "$1" -mindepth 1 -maxdepth 1 -type d -name '20*Z' 2>/dev/null | sed 's#.*/##' | LC_ALL=C sort; }
# Names on the drive, plus the ones a dry run would have added.
drive_names() {
  {
    find "$1" -maxdepth 1 -type f -name '20*Z.tar.age' 2>/dev/null
    printf '%s' "$planned" | grep -F "$1/20" || true
  } | sed -e 's#.*/##' -e 's#\.tar\.age$##' | LC_ALL=C sort -u
}
last_passed() { # newest full with a passing restore test that is still on the Mac
  awk '$2 == "full" && $3 == "pass" {print $4}' "$TEST_LOG" 2>/dev/null | LC_ALL=C sort -ru | while read -r n; do
    [ -d "$SRC/full/$n" ] && echo "$n" && break
  done
}

# 1. webui.db. SQLite's own backup, run inside the container that writes the
# file: file locks do not reliably cross the Docker VM, so a copy from the Mac
# could be torn.
backup_webui() {
  local ts dir tmp newest
  [ -f "$WEBUI_DATA/webui.db" ] || {
    log "no webui.db at $WEBUI_DATA: skipped"
    return 0
  }
  newest=$(snapshots "$SRC/webui" | tail -1)
  ts=$(date -u +%Y%m%dT%H%M%SZ)
  [ "${newest:0:8}" != "${ts:0:8}" ] || return 0
  dir="$SRC/webui/$ts"
  if [ -n "$DRY" ]; then
    log "would back up webui.db ($(mb "$(size_kb "$WEBUI_DATA/webui.db")") before compression) -> $dir"
    return 0
  fi
  tmp="$dir.partial"
  mkdir -p "$tmp" || return 1
  if docker exec -i "$WEBUI_CONTAINER" python3 - <<'PY' | gzip >"$tmp/webui.db.gz" && gzip -t "$tmp/webui.db.gz"; then
import os, shutil, sqlite3, sys, tempfile
fd, path = tempfile.mkstemp(suffix=".db")
os.close(fd)
try:
    src = sqlite3.connect("file:/app/backend/data/webui.db?mode=ro", uri=True, timeout=30)
    dst = sqlite3.connect(path)
    src.backup(dst)
    if dst.execute("pragma integrity_check").fetchone()[0] != "ok":
        sys.exit("integrity check failed")
    dst.close()
    with open(path, "rb") as f:
        shutil.copyfileobj(f, sys.stdout.buffer)
finally:
    os.unlink(path)
PY
    mv "$tmp" "$dir" && log "webui.db -> $dir ($(mb "$(size_kb "$dir")"))"
  else
    rm -rf "$tmp"
    return 1
  fi
}
backup_webui || {
  fails=$((fails + 1))
  log "webui.db backup failed"
}

finish() {
  log "done: copied=$copied moved=$moved pruned=$pruned failures=$fails mac_freed=$(mb "$mac_kb") drive_freed=$(mb "$drive_kb")"
  [ "$fails" -eq 0 ] || {
    notify "$fails Chad backup steps failed: see ~/Library/Logs/expansion-backup.log"
    exit 1
  }
  exit 0
}

[ -d "$DRIVE" ] && [[ "$("$MOUNT_CMD")" == *" on $DRIVE "* ]] || {
  log "drive $DRIVE not mounted; nothing copied, moved or deleted"
  notify "Expansion drive not mounted; Chad backups were not copied"
  finish
}
if [ -z "$DRY" ]; then
  command -v age >/dev/null || die "age not installed"
  [ -s "$RECIPIENT_FILE" ] || die "no age recipient at $RECIPIENT_FILE"
  RECIPIENT=$(cat "$RECIPIENT_FILE")
  KEY=$(mktemp "${TMPDIR:-/tmp}/expbk.XXXXXX")
  chmod 600 "$KEY"
  security find-generic-password -s "$KEYCHAIN_ITEM" -w >"$KEY" 2>/dev/null || die "age key $KEYCHAIN_ITEM not in Keychain"
  [ "$(age-keygen -y "$KEY" 2>/dev/null)" = "$RECIPIENT" ] || die "Keychain key does not match $RECIPIENT_FILE"
fi

# 2. mirror the scheduled snapshots
for kind in memory/gbrain memory/lancedb full webui; do
  for name in $(snapshots "$SRC/$kind"); do
    out="$DEST/${kind#memory/}/$name.tar.age"
    on_drive "$out" && continue
    if archive "$out" "$SRC/$kind/$name"; then
      copied=$((copied + 1))
      log "${DRY:+would copy }$SRC/$kind/$name ($(mb "$(size_kb "$SRC/$kind/$name")")) -> $out"
    else
      fails=$((fails + 1))
    fi
  done
done

# 3. move old pre-change backups
for d in "$SRC"/*; do
  [ -e "$d" ] || continue
  name=$(basename "$d")
  [[ "$KEEP_DIRS" == *" $name "* ]] && continue
  older_than "$d" "$ADHOC_DAYS" || continue
  move_out "$ADHOC_DEST/$name.tar.age" "older than $ADHOC_DAYS days" "$d"
done
# Backups other tools left outside $SRC. The archive name carries the path.
for d in "$NEMO"/gateways/*/rebuild-backups/* "$NEMO"/state/gbrain-upgrade-backup-* "$NEMO"/openwebui/backups/*; do
  [ -e "$d" ] || continue
  older_than "$d" "$ADHOC_DAYS" || continue
  rel=${d#"$NEMO"/}
  move_out "$ADHOC_DEST/$(printf '%s' "$rel" | tr '/' '_').tar.age" "older than $ADHOC_DAYS days" "$d"
done
# webui.db.bak*, newest first; a -wal or -shm file travels with its database.
i=0
while IFS= read -r f; do
  [ -n "$f" ] || continue
  i=$((i + 1))
  [ "$i" -gt "$KEEP_WEBUI_BAK" ] || continue
  older_than "$f" "$WEBUI_BAK_DAYS" || continue
  set -- "$f"
  for side in "$f-wal" "$f-shm"; do [ -e "$side" ] && set -- "$@" "$side"; done
  move_out "$ADHOC_DEST/$(basename "$f").tar.age" "older than $WEBUI_BAK_DAYS days" "$@"
done <<LIST
$(find "$WEBUI_DATA" -maxdepth 1 -type f -name 'webui.db.bak*' ! -name '*-wal' ! -name '*-shm' -exec ls -t {} + 2>/dev/null)
LIST

# 4. Mac retention
passed=$(last_passed)
keep=$(snapshots "$SRC/full" | keep_set "$KEEP_FULL_MAC" 0 0 0)
for name in $(snapshots "$SRC/full"); do
  has_line "$keep" "$name" && continue
  [ "$name" = "$passed" ] && continue
  if [ -z "$passed" ] || [[ "$passed" < "$name" ]]; then
    log "keep $name on the Mac: no newer full has passed a restore test"
  elif ! on_drive "$DEST/full/$name.tar.age"; then
    log "keep $name on the Mac: no copy on the drive yet"
  else
    remove mac "beyond the newest $KEEP_FULL_MAC; on the drive; $passed passed its restore test" "$SRC/full/$name" && pruned=$((pruned + 1))
  fi
done
keep=$(snapshots "$SRC/webui" | keep_set 1 "$KEEP_WEBUI_DAILY" "$KEEP_WEBUI_WEEKLY" 0)
for name in $(snapshots "$SRC/webui"); do
  has_line "$keep" "$name" && continue
  on_drive "$DEST/webui/$name.tar.age" || continue
  remove mac "beyond $KEEP_WEBUI_DAILY daily and $KEEP_WEBUI_WEEKLY weekly; on the drive" "$SRC/webui/$name" && pruned=$((pruned + 1))
done
for d in "$SRC"/full/20*Z.failed; do
  [ -d "$d" ] && older_than "$d" "$FAILED_DAYS" || continue
  remove mac "failed backup older than $FAILED_DAYS days" "$d" && pruned=$((pruned + 1))
done

# 5. drive retention
trim_drive() { # kind newest daily weekly monthly [always-keep]
  local names keep name
  names=$(drive_names "$DEST/$1")
  [ -n "$names" ] || return 0
  keep=$(printf '%s\n' "$names" | keep_set "$2" "$3" "$4" "$5") || return 1
  for name in $names; do
    has_line "$keep" "$name" && continue
    [ "$name" = "${6:-}" ] && continue
    remove drive "beyond the drive's retention for $1" "$DEST/$1/$name.tar.age" && pruned=$((pruned + 1))
  done
}
trim_drive full "$KEEP_DRIVE_FULL" 0 "$KEEP_DRIVE_FULL_WEEKLY" "$KEEP_DRIVE_FULL_MONTHLY" "$passed"
trim_drive gbrain "$KEEP_DRIVE_GBRAIN" 0 0 0
trim_drive lancedb "$KEEP_DRIVE_LANCEDB" 0 0 0
trim_drive webui "$KEEP_DRIVE_WEBUI" 0 0 0
while IFS= read -r f; do
  [ -z "$f" ] || remove drive "unfinished copy from an earlier run" "$f"
done <<LIST
$(find "$DEST" "$ADHOC_DEST" -type f -name '*.partial' -mtime +1 2>/dev/null)
LIST

finish
