#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Back up Chad's long-term memory from the Mac. The plan, with its reasons, is
# docs/design/chad-memory-backup-plan.md.
#
#   chad-memory-backup.sh tick        launchd, hourly: everything that is due
#   chad-memory-backup.sh lancedb     LanceDB snapshot to the Mac (skips if unchanged)
#   chad-memory-backup.sh gbrain      gbrain PGLite cold copy to the Mac
#   chad-memory-backup.sh offsite     age-encrypt the newest snapshots, upload as release assets
#   chad-memory-backup.sh prune       apply retention on the Mac and on GitHub
#   chad-memory-backup.sh status      newest backup ages; exit 1 when one is overdue
#   chad-memory-backup.sh restore-lancedb [--if-empty] [SNAPSHOT_DIR]
#                                     put a snapshot back (recover runs it with --if-empty)
#   chad-memory-backup.sh restore-gbrain [--if-empty] [SNAPSHOT_DIR]
#                                     same for gbrain; the brain it replaces is kept beside it
#
# The pod is read as the sandbox user. Only the LanceDB directory and
# brain.pglite are copied: never credentials, identity, devices or config. A
# snapshot whose tar holds any other path is refused. Nothing leaves the Mac
# unencrypted, the age private key never enters the pod, and the upload uses
# the Mac's GitHub credential. Logs carry counts, sizes and hashes only.
set -uo pipefail

ROOT="${CHAD_MEMORY_BACKUP_DIR:-$HOME/.nemoclaw/backups/memory}"
HERE="$(cd "$(dirname "$0")" && pwd)"
MODE="${CHAD_SANDBOX_MODE:-pod}"
KHOST="${CHAD_DOCKER_HOST:-openshell-cluster-nemoclaw}"
NS="${CHAD_K8S_NS:-openshell}"
POD="${CHAD_POD:-chad}"
CONTAINER="${CHAD_SANDBOX_CONTAINER:-}"
REPO="${CHAD_MEMORY_BACKUP_REPO:-tantodefi/chad-memory-backups}"
RECIPIENT_FILE="${CHAD_MEMORY_BACKUP_RECIPIENT:-$ROOT/age-recipient.txt}"
OPENCLAW_JSON=/sandbox/.openclaw/openclaw.json
GBRAIN_DIR=/sandbox/.gbrain
# Where chad-ops memory-register puts LanceDB. recover restores LanceDB before
# that step has written dbPath to a wiped openclaw.json.
LANCEDB_DEFAULT_PATH=/sandbox/.openclaw-data/memory/lancedb
# The embedder a snapshot's vectors come from. Each snapshot's manifest records
# it since 2026-12-22; older ones name none and were all made with nemotron
# (NVIDIA), so that is the fallback. A restore must label the brain with the
# model its vectors came from, or search compares vectors of two models.
GBRAIN_LEGACY_EMBED_MODEL=nvidia:nvidia/nemotron-3.5-embed-1b GBRAIN_LEGACY_EMBED_DIMS=1536
LANCEDB_MODULE_DIRS="/usr/local/lib/chad-plugins/memory-lancedb /sandbox/.openclaw/plugin-runtimes/memory-lancedb /sandbox/.openclaw/plugin-runtime-deps"
LANCEDB_RUNTIME_DIRS="/usr/local/lib/chad-plugins/memory-lancedb /usr/local/lib/node_modules/openclaw/dist/extensions/memory-lancedb /sandbox/.openclaw/plugin-runtimes/memory-lancedb"
# Retention (docs/design/chad-memory-backup-plan.md#retention).
KEEP_HOURLY="${KEEP_HOURLY:-48}" KEEP_DAILY="${KEEP_DAILY:-30}" KEEP_MONTHLY="${KEEP_MONTHLY:-12}"
KEEP_GBRAIN_WEEKLY="${KEEP_GBRAIN_WEEKLY:-8}"
KEEP_REMOTE_DAILY="${KEEP_REMOTE_DAILY:-30}" KEEP_REMOTE_WEEKLY="${KEEP_REMOTE_WEEKLY:-12}"
# Freshness limits for status and `chad-ops doctor`.
MAX_LANCEDB_AGE_MIN="${MAX_LANCEDB_AGE_MIN:-120}" MAX_GBRAIN_AGE_DAYS="${MAX_GBRAIN_AGE_DAYS:-8}"
GBRAIN_EVERY_DAYS="${GBRAIN_EVERY_DAYS:-7}"
# Hours (UTC) when the weekly gbrain copy may run: away from the 6-hourly
# chad-state backup at about 03/09/15/21:06, whose gbrain load once caused an OOM.
GBRAIN_HOURS="${GBRAIN_HOURS:-11 12}"

log() { echo "[memory-backup] $*"; }
warn() { echo "[memory-backup] ! $*" >&2; }
stamp() { date -u +%Y%m%dT%H%M%SZ; }
now() { date -u +%s; }
umask 077

# ── Transport: run as the sandbox user, HOME=/sandbox ──
# px CMD runs with no stdin; pxi CMD streams stdin through.
px() {
  if [ "$MODE" = container ]; then
    docker exec -u sandbox -e HOME=/sandbox "$CONTAINER" sh -c "$1" </dev/null
  else
    docker exec "$KHOST" kubectl exec -n "$NS" "$POD" -- su sandbox -s /bin/sh -c "HOME=/sandbox; export HOME; $1" </dev/null
  fi
}
pxi() {
  if [ "$MODE" = container ]; then
    docker exec -i -u sandbox -e HOME=/sandbox "$CONTAINER" sh -c "$1"
  else
    docker exec -i "$KHOST" kubectl exec -i -n "$NS" "$POD" -- su sandbox -s /bin/sh -c "HOME=/sandbox; export HOME; $1"
  fi
}

# A path we will quote into a remote shell: absolute, under /sandbox, plain characters.
safe_path() { [[ "$1" =~ ^/sandbox/[A-Za-z0-9._/-]+$ ]] && [[ "$1" != *..* ]]; }
# The LanceDB library may sit outside /sandbox (/usr/local/lib/chad-plugins).
safe_abs() { [[ "$1" =~ ^/[A-Za-z0-9._/@-]+$ ]] && [[ "$1" != *..* ]]; }

# lancedb_embed_model -> memory-lancedb's embedding model in openclaw.json, or nothing.
lancedb_embed_model() {
  px "python3 -c 'import json; c = json.load(open(\"$OPENCLAW_JSON\")); print(((c.get(\"plugins\") or {}).get(\"entries\", {}).get(\"memory-lancedb\", {}).get(\"config\", {}).get(\"embedding\") or {}).get(\"model\", \"\"))'" 2>/dev/null | tail -1
}

lancedb_path() {
  local p
  p=$(px "python3 -c 'import json; c = json.load(open(\"$OPENCLAW_JSON\")); print(c[\"plugins\"][\"entries\"][\"memory-lancedb\"][\"config\"][\"dbPath\"])'" 2>/dev/null | tail -1)
  p="${p%/}"
  safe_path "$p" || return 1
  echo "$p"
}

# The @lancedb/lancedb package if one is installed; otherwise the plugin's own
# lancedb-runtime.js, which is how newer openclaw images ship LanceDB.
lancedb_module() {
  local m
  m=$(px "find $LANCEDB_MODULE_DIRS -maxdepth 7 -type d -path '*/node_modules/@lancedb/lancedb' 2>/dev/null | head -1" 2>/dev/null | tail -1)
  [ -n "$m" ] || m=$(px "find $LANCEDB_RUNTIME_DIRS -maxdepth 5 -type f -path '*memory-lancedb*' -name lancedb-runtime.js 2>/dev/null | head -1" 2>/dev/null | tail -1)
  echo "$m"
}

# Fingerprint: every file's path and size. A new LanceDB version adds files.
lancedb_fingerprint() {
  px "cd '$1' && find . -type f | LC_ALL=C sort | while read -r f; do echo \"\$f \$(wc -c <\"\$f\")\"; done | sha256sum | cut -c1-64" 2>/dev/null | tail -1
}

# Every tar entry must sit under $2/ (or be $2 itself).
tar_only_under() {
  local bad
  bad=$(tar tzf "$1" 2>/dev/null | awk -v top="$2" '$0 != top && $0 != top "/" && index($0, top "/") != 1' | head -1)
  [ -z "$bad" ] && tar tzf "$1" >/dev/null 2>&1
}

sha() { shasum -a 256 "$1" | cut -c1-64; }

write_manifest() { # dir kind key=value...
  local dir="$1" kind="$2"
  shift 2
  python3 - "$dir/manifest.json" "$kind" "$@" <<'PY'
import json, sys
path, kind, *pairs = sys.argv[1:]
m = {"kind": kind}
for p in pairs:
    k, _, v = p.partition("=")
    try:
        m[k] = json.loads(v)
    except ValueError:
        m[k] = v
json.dump(m, open(path, "w"), indent=2, sort_keys=True)
PY
}

cmd_lancedb() {
  local force="${1:-}" db fp last ts out top mod man rows
  db=$(lancedb_path) || {
    warn "lancedb: dbPath not found in openclaw.json (or not a plain /sandbox path)"
    return 1
  }
  fp=$(lancedb_fingerprint "$db")
  [[ "$fp" =~ ^[0-9a-f]{64}$ ]] || {
    warn "lancedb: cannot read $db"
    return 1
  }
  last=$(cat "$ROOT/state/lancedb.fingerprint" 2>/dev/null)
  if [ "$force" != --force ] && [ "$fp" = "$last" ]; then
    # An empty store never changes either: say so instead of "unchanged"
    # (2026-12-19 to 12-22 this hid that nothing was being stored).
    if [ "$(newest_lancedb_rows)" = 0 ]; then
      log "lancedb: still empty (0 memories) — nothing to snapshot; memory capture is storing nothing"
    else
      log "lancedb: unchanged since the last snapshot — skipped"
    fi
    return 0
  fi
  ts=$(stamp)
  out="$ROOT/lancedb/$ts"
  top=$(basename "$db")
  mkdir -p "$out" "$ROOT/state"
  if ! px "tar czf - -C '$(dirname "$db")' '$top'" >"$out/lancedb.tar.gz" 2>/dev/null || ! tar_only_under "$out/lancedb.tar.gz" "$top"; then
    warn "lancedb: snapshot failed or held paths outside $top/ — discarded"
    rm -rf "$out"
    return 1
  fi
  mod=$(lancedb_module)
  man='{}'
  if [ -n "$mod" ] && safe_abs "$mod"; then
    man=$(pxi "node --input-type=module-typescript - '$mod' '$db'" <"$HERE/chad-memory/lancedb-manifest.mts" 2>/dev/null | grep '^{' | tail -1)
    [ -n "$man" ] || man='{}'
  fi
  rows=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("rows", ""))' "$man" 2>/dev/null)
  write_manifest "$out" lancedb created_at="\"$ts\"" db_path="\"$db\"" top="\"$top\"" \
    fingerprint="\"$fp\"" tar_sha256="\"$(sha "$out/lancedb.tar.gz")\"" \
    tar_bytes="$(wc -c <"$out/lancedb.tar.gz" | tr -d ' ')" lancedb="$man" \
    embedding_model="$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1] or None))' "$(lancedb_embed_model)")"
  echo "$fp" >"$ROOT/state/lancedb.fingerprint"
  log "lancedb: snapshot $ts ($(wc -c <"$out/lancedb.tar.gz" | tr -d ' ') bytes, rows=${rows:-unknown})"
}

newest() { find "$ROOT/$1" -mindepth 1 -maxdepth 1 -type d -name '20*Z' 2>/dev/null | LC_ALL=C sort | tail -1; }
# newest_lancedb_rows -> rows in the newest LanceDB snapshot: 0 for an empty
# store (no table counts as 0), empty when the manifest does not say.
newest_lancedb_rows() {
  local d
  d=$(newest lancedb)
  [ -n "$d" ] && [ -f "$d/manifest.json" ] && manifest_get "$d/manifest.json" lancedb.rows
}
age_min() { # minutes since a 20YYMMDDTHHMMSSZ directory name
  local t
  t=$(python3 -c 'import calendar,sys,time; print(calendar.timegm(time.strptime(sys.argv[1], "%Y%m%dT%H%M%SZ")))' "$(basename "$1")" 2>/dev/null) || return 1
  echo $((($(now) - t) / 60))
}

cmd_gbrain() {
  local ts out
  ts=$(stamp)
  out="$ROOT/gbrain/$ts"
  mkdir -p "$out"
  # Cold copy: stop a running `gbrain serve`, hold gbrain's owner lock while
  # tar reads, restart serve. No gbrain command loads the database here.
  if ! px "set -e; cd $GBRAIN_DIR; pid=\$(pgrep -f '^[^ ]*gbrain-bin .*serve' | head -1 || true)
if [ -n \"\$pid\" ]; then kill \"\$pid\"; for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 \"\$pid\" 2>/dev/null || break; sleep 1; done; fi
rc=0; flock -w 300 brain.pglite.gbrain-owner.lock tar czf - brain.pglite || rc=\$?
if [ -n \"\$pid\" ]; then (nohup gbrain serve >/dev/null 2>&1 &); fi
exit \$rc" >"$out/gbrain.tar.gz" 2>/dev/null || ! tar_only_under "$out/gbrain.tar.gz" brain.pglite; then
    warn "gbrain: copy failed (lock busy, or paths outside brain.pglite/) — discarded"
    rm -rf "$out"
    return 1
  fi
  local stats pages chunks
  stats=$(px "timeout 180 gbrain stats 2>/dev/null" 2>/dev/null)
  pages=$(printf '%s\n' "$stats" | awk '/^Pages:/{print $2}')
  chunks=$(printf '%s\n' "$stats" | awk '/^Chunks:/{print $2}')
  # An empty brain means a wiped sandbox, not a backup: kept as the newest copy
  # it would be what the next restore picks.
  if [ "$pages" = 0 ]; then
    warn "gbrain: the brain is empty (0 pages) — not kept as a snapshot"
    rm -rf "$out"
    return 1
  fi
  local emodel edims
  read -r emodel edims <<<"$(px "python3 -c \"import json;c=json.load(open('$GBRAIN_DIR/config.json'));print(c.get('embedding_model',''),c.get('embedding_dimensions',''))\"" 2>/dev/null | tail -1)"
  [[ "$edims" =~ ^[0-9]+$ ]] || edims=null
  write_manifest "$out" gbrain created_at="\"$ts\"" top='"brain.pglite"' \
    tar_sha256="\"$(sha "$out/gbrain.tar.gz")\"" tar_bytes="$(wc -c <"$out/gbrain.tar.gz" | tr -d ' ')" \
    pages="${pages:-null}" chunks="${chunks:-null}" \
    embedding_model="$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1] or None))' "$emodel")" embedding_dimensions="$edims"
  log "gbrain: snapshot $ts ($(wc -c <"$out/gbrain.tar.gz" | tr -d ' ') bytes, pages=${pages:-unknown})"
}

gh_token() {
  [ -n "${CHAD_MEMORY_BACKUP_TOKEN:-}" ] && {
    echo "$CHAD_MEMORY_BACKUP_TOKEN"
    return
  }
  printf 'protocol=https\nhost=github.com\n\n' | GIT_TERMINAL_PROMPT=0 git credential fill 2>/dev/null | sed -n 's/^password=//p'
}

# Upload FILE as asset NAME on release TAG (created if missing).
upload_asset() {
  local tag="$1" file="$2" name="$3" tok id
  tok=$(gh_token)
  [ -n "$tok" ] || {
    warn "offsite: no GitHub credential on this Mac"
    return 1
  }
  id=$(GH_TOKEN="$tok" gh api "repos/$REPO/releases/tags/$tag" --jq .id 2>/dev/null) \
    || id=$(GH_TOKEN="$tok" gh api "repos/$REPO/releases" -f tag_name="$tag" -f name="$tag" \
      -f body="Encrypted Chad memory backup. Restore: docs/design/chad-memory-backup-plan.md" --jq .id 2>/dev/null)
  [[ "$id" =~ ^[0-9]+$ ]] || {
    warn "offsite: cannot create release $tag in $REPO"
    return 1
  }
  GH_TOKEN="$tok" gh api --method POST -H "Content-Type: application/octet-stream" \
    "https://uploads.github.com/repos/$REPO/releases/$id/assets?name=$name" --input "$file" --jq .id >/dev/null 2>&1
}

cmd_offsite() {
  local recipient kind dir tag tmp uploaded=0
  command -v age >/dev/null || {
    warn "offsite: age is not installed — skipped"
    return 1
  }
  recipient=$(grep -E '^age1[0-9a-z]+$' "$RECIPIENT_FILE" 2>/dev/null | head -1)
  [ -n "$recipient" ] || {
    warn "offsite: no age recipient in $RECIPIENT_FILE — skipped"
    return 1
  }
  for kind in lancedb gbrain; do
    dir=$(newest "$kind")
    [ -n "$dir" ] || continue
    [ -f "$dir/.uploaded" ] && continue
    tag="$kind-$(basename "$dir")"
    tmp=$(mktemp -d)
    if age -r "$recipient" -o "$tmp/$kind.tar.gz.age" "$dir/$kind.tar.gz" \
      && upload_asset "$tag" "$tmp/$kind.tar.gz.age" "$kind.tar.gz.age" \
      && upload_asset "$tag" "$dir/manifest.json" manifest.json; then
      date -u +%FT%TZ >"$dir/.uploaded"
      log "offsite: uploaded $tag"
      uploaded=$((uploaded + 1))
    else
      warn "offsite: upload of $tag failed — retried next run"
    fi
    rm -rf "$tmp"
  done
  date -u +%FT%TZ >"$ROOT/state/offsite-last"
  log "offsite: $uploaded uploaded"
}

# Names (20YYMMDDTHHMMSSZ) to keep: newest $1, then newest per day for $2
# days, then newest per month for $3 months. Reads names on stdin.
keep_set() {
  python3 -c '
import sys
h, d, m = (int(x) for x in sys.argv[1:4])
names = sorted({l.strip() for l in sys.stdin if l.strip()}, reverse=True)
keep, days, months = set(names[:h]), set(), set()
for n in names:
    if len(days) < d and n[:8] not in days:
        days.add(n[:8]); keep.add(n)
    if len(months) < m and n[:6] not in months:
        months.add(n[:6]); keep.add(n)
print("\n".join(sorted(keep)))' "$1" "$2" "$3"
}

prune_local() { # kind hourly daily monthly
  local kind="$1" keep tested n=0 dir
  [ -d "$ROOT/$kind" ] || return 0
  keep=$(find "$ROOT/$kind" -mindepth 1 -maxdepth 1 -type d -name '20*Z' -exec basename {} \; | keep_set "$2" "$3" "$4")
  tested=$(awk -v k="$kind" '$2 == k && $3 == "pass" {print $4}' "$ROOT/restore-tests.log" 2>/dev/null | tail -1)
  for dir in "$ROOT/$kind"/20*Z; do
    [ -d "$dir" ] || continue
    case $'\n'"$keep"$'\n' in *$'\n'"$(basename "$dir")"$'\n'*) continue ;; esac
    [ "$(basename "$dir")" = "$tested" ] && continue
    rm -rf "$dir" && n=$((n + 1))
  done
  log "prune: $kind removed $n local snapshot(s)"
}

prune_remote() {
  local tok tags keep tested tag n=0
  tok=$(gh_token)
  [ -n "$tok" ] || return 0
  tags=$(GH_TOKEN="$tok" gh api --paginate "repos/$REPO/releases" --jq '.[].tag_name' 2>/dev/null) || return 0
  tested=$(awk '$3 == "pass" {print $2 "-" $4}' "$ROOT/restore-tests.log" 2>/dev/null | tail -2)
  for kind in lancedb gbrain; do
    if [ "$kind" = lancedb ]; then
      keep=$(printf '%s\n' "$tags" | sed -n "s/^$kind-//p" | keep_set 0 "$KEEP_REMOTE_DAILY" "$KEEP_MONTHLY")
    else
      keep=$(printf '%s\n' "$tags" | sed -n "s/^$kind-//p" | keep_set "$KEEP_REMOTE_WEEKLY" 0 0)
    fi
    for tag in $(printf '%s\n' "$tags" | grep "^$kind-"); do
      case $'\n'"$keep"$'\n' in *$'\n'"${tag#"$kind"-}"$'\n'*) continue ;; esac
      case $'\n'"$tested"$'\n' in *$'\n'"$tag"$'\n'*) continue ;; esac
      local id
      id=$(GH_TOKEN="$tok" gh api "repos/$REPO/releases/tags/$tag" --jq .id 2>/dev/null) || continue
      GH_TOKEN="$tok" gh api --method DELETE "repos/$REPO/releases/$id" >/dev/null 2>&1 \
        && GH_TOKEN="$tok" gh api --method DELETE "repos/$REPO/git/refs/tags/$tag" >/dev/null 2>&1
      n=$((n + 1))
    done
  done
  log "prune: removed $n remote release(s)"
}

cmd_prune() {
  prune_local lancedb "$KEEP_HOURLY" "$KEEP_DAILY" "$KEEP_MONTHLY"
  prune_local gbrain "$KEEP_GBRAIN_WEEKLY" 0 0
  [ "${1:-}" = --local ] || prune_remote
  date -u +%FT%TZ >"$ROOT/state/prune-last"
}

cmd_status() {
  local rc=0 d m
  d=$(newest lancedb)
  if [ -z "$d" ]; then
    echo "lancedb: no snapshot"
    rc=1
  else
    m=$(age_min "$d")
    # An unchanged LanceDB is skipped, so judge freshness by the last check too.
    local chk
    chk=$(find "$ROOT/state/lancedb.checked" -mmin -"$MAX_LANCEDB_AGE_MIN" 2>/dev/null)
    # Fresh is not healthy: an empty store is backed up on time too.
    echo "lancedb: newest $(basename "$d") (${m} min ago)$([ -n "$chk" ] && echo ', checked recently')$([ "$(newest_lancedb_rows)" = 0 ] && echo ', EMPTY (0 memories)')"
    [ "$m" -le "$MAX_LANCEDB_AGE_MIN" ] || [ -n "$chk" ] || rc=1
  fi
  d=$(newest gbrain)
  if [ -z "$d" ]; then
    echo "gbrain: no snapshot"
    rc=1
  else
    m=$(age_min "$d")
    echo "gbrain: newest $(basename "$d") ($((m / 1440)) days ago)"
    [ "$m" -le $((MAX_GBRAIN_AGE_DAYS * 1440)) ] || rc=1
  fi
  echo "offsite: last run $(cat "$ROOT/state/offsite-last" 2>/dev/null || echo never)"
  echo "restore test: $(tail -1 "$ROOT/restore-tests.log" 2>/dev/null || echo never)"
  return "$rc"
}

manifest_get() { python3 -c 'import json,sys
m = json.load(open(sys.argv[1]))
for k in sys.argv[2].split("."):
    m = m.get(k) if isinstance(m, dict) else None
print("" if m is None else m)' "$1" "$2" 2>/dev/null; }

lancedb_rows() { # rows in the sandbox table now; empty when unknown
  local mod="$1" db="$2"
  [ -n "$mod" ] && safe_abs "$mod" || return 0
  pxi "node --input-type=module-typescript - '$mod' '$db'" <"$HERE/chad-memory/lancedb-manifest.mts" 2>/dev/null | grep '^{' | tail -1 \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["rows"])' 2>/dev/null
}

# Put a LanceDB snapshot back. Never deletes: a table already in place is
# moved aside to <dbPath>.pre-restore-<time>. With --if-empty, does nothing
# unless the sandbox table is missing or has 0 rows (recover runs it this way).
cmd_restore_lancedb() {
  local if_empty="" snap="" db mod rows top want ts
  while [ $# -gt 0 ]; do
    case "$1" in --if-empty) if_empty=1 ;; *) snap="$1" ;; esac
    shift
  done
  if ! db=$(lancedb_path); then
    if px "grep -q '\"dbPath\"' '$OPENCLAW_JSON'" 2>/dev/null; then
      warn "restore: dbPath in openclaw.json is not a plain /sandbox path"
      return 1
    fi
    db=$LANCEDB_DEFAULT_PATH
  fi
  mod=$(lancedb_module)
  rows=$(lancedb_rows "$mod" "$db")
  if [ -n "$if_empty" ] && [ -n "$rows" ] && [ "$rows" -gt 0 ]; then
    log "restore: sandbox LanceDB has $rows rows — left as is"
    return 0
  fi
  if [ -z "$snap" ]; then # newest snapshot that holds rows (or whose count is unknown)
    local d r
    for d in $(find "$ROOT/lancedb" -mindepth 1 -maxdepth 1 -type d -name '20*Z' 2>/dev/null | LC_ALL=C sort -r); do
      r=$(manifest_get "$d/manifest.json" lancedb.rows)
      [ "$r" = 0 ] && continue
      snap="$d"
      break
    done
  fi
  [ -n "$snap" ] && [ -f "$snap/lancedb.tar.gz" ] || {
    warn "restore: no LanceDB snapshot on this Mac (offsite copies need the age key: see the plan)"
    return 1
  }
  if [ "$(sha "$snap/lancedb.tar.gz")" != "$(manifest_get "$snap/manifest.json" tar_sha256)" ]; then
    warn "restore: $(basename "$snap") does not match its manifest hash — refused"
    return 1
  fi
  # Vectors from another embedding model cannot be searched with this one
  # (2026-12-22: nemotron 2048d -> OpenRouter text-embedding-3-small 1536d).
  # Snapshots from before then name no model and are let through.
  local smodel cmodel
  smodel=$(manifest_get "$snap/manifest.json" embedding_model)
  cmodel=$(lancedb_embed_model)
  if [ -n "$smodel" ] && [ -n "$cmodel" ] && [ "$smodel" != "$cmodel" ]; then
    warn "restore: $(basename "$snap") was embedded with $smodel, the plugin now uses $cmodel — refused"
    return 1
  fi
  top=$(manifest_get "$snap/manifest.json" top)
  [[ "$top" =~ ^[A-Za-z0-9._-]+$ ]] && tar_only_under "$snap/lancedb.tar.gz" "$top" || {
    warn "restore: $(basename "$snap") holds unexpected paths — refused"
    return 1
  }
  ts=$(stamp)
  if ! pxi "set -e; parent='$(dirname "$db")'; name='$(basename "$db")'; mkdir -p \"\$parent\"
t=\$(mktemp -d \"\$parent/.restore.XXXXXX\"); tar xzf - -C \"\$t\"
[ -d \"\$t/$top\" ]
if [ -e \"\$parent/\$name\" ]; then mv \"\$parent/\$name\" \"\$parent/\$name.pre-restore-$ts\"; fi
mv \"\$t/$top\" \"\$parent/\$name\"; rmdir \"\$t\"" <"$snap/lancedb.tar.gz" >/dev/null 2>&1; then
    warn "restore: copying $(basename "$snap") into the sandbox failed"
    return 1
  fi
  want=$(manifest_get "$snap/manifest.json" lancedb.rows)
  rows=$(lancedb_rows "$mod" "$db")
  if [ -n "$want" ] && [ -n "$rows" ] && [ "$rows" != "$want" ]; then
    warn "restore: $(basename "$snap") restored but has $rows rows, expected $want"
    return 1
  fi
  log "restore: LanceDB from $(basename "$snap") (rows=${rows:-unknown})"
}

gbrain_pages() { px "timeout 180 gbrain stats 2>/dev/null" 2>/dev/null | awk '/^Pages:/{print $2}'; }

# Second chance when the import from chad-state fails (2026-12-16, 2026-12-19):
# the cold copy is at most a week old and needs no import.
cmd_restore_gbrain() {
  local if_empty="" snap="" pages want d r ts
  while [ $# -gt 0 ]; do
    case "$1" in --if-empty) if_empty=1 ;; *) snap="$1" ;; esac
    shift
  done
  if [ -n "$if_empty" ]; then
    pages=$(gbrain_pages)
    # No brain at all counts as empty: when GitHub is unreachable, recover's
    # import never runs `gbrain init`. An unreachable pod prints nothing here.
    if [[ ! "$pages" =~ ^[0-9]+$ ]] && [ "$(px "[ -e $GBRAIN_DIR/brain.pglite ] || echo absent" 2>/dev/null)" = absent ]; then
      pages=0
    fi
    [[ "$pages" =~ ^[0-9]+$ ]] || {
      warn "restore: cannot read gbrain's page count — left as is"
      return 1
    }
    if [ "$pages" -gt 0 ]; then
      log "restore: gbrain has $pages pages — left as is"
      return 0
    fi
  fi
  if [ -z "$snap" ]; then # newest snapshot known to hold pages
    for d in $(find "$ROOT/gbrain" -mindepth 1 -maxdepth 1 -type d -name '20*Z' 2>/dev/null | LC_ALL=C sort -r); do
      r=$(manifest_get "$d/manifest.json" pages)
      [[ "$r" =~ ^[0-9]+$ ]] && [ "$r" -gt 0 ] || continue
      snap="$d"
      break
    done
  fi
  [ -n "$snap" ] && [ -f "$snap/gbrain.tar.gz" ] || {
    warn "restore: no gbrain snapshot with pages on this Mac"
    return 1
  }
  if [ "$(sha "$snap/gbrain.tar.gz")" != "$(manifest_get "$snap/manifest.json" tar_sha256)" ] \
    || ! tar_only_under "$snap/gbrain.tar.gz" brain.pglite; then
    warn "restore: $(basename "$snap") does not match its manifest, or holds other paths — refused"
    return 1
  fi
  local rmodel rdims
  rmodel=$(manifest_get "$snap/manifest.json" embedding_model)
  rdims=$(manifest_get "$snap/manifest.json" embedding_dimensions)
  if [ -z "$rmodel" ]; then
    rmodel=$GBRAIN_LEGACY_EMBED_MODEL rdims=$GBRAIN_LEGACY_EMBED_DIMS
  fi
  [[ "$rmodel" =~ ^[A-Za-z0-9._:/-]+$ && "$rdims" =~ ^[0-9]+$ ]] || {
    warn "restore: $(basename "$snap") names an unusable embedder (${rmodel:-?} @ ${rdims:-?}) — refused"
    return 1
  }
  ts=$(stamp)
  # Unpack beside the live brain, then swap under gbrain's owner lock. The old
  # brain is renamed, never deleted.
  if ! pxi "set -e; umask 077; mkdir -p $GBRAIN_DIR; cd $GBRAIN_DIR; t=\$(mktemp -d .restore.XXXXXX); tar xzf - -C \"\$t\"; [ -d \"\$t/brain.pglite\" ]
for p in \$(pgrep -f '^[^ ]*gbrain-bin .*serve' || true); do kill \"\$p\" 2>/dev/null || true; done
T=\"\$t\" flock -w 120 brain.pglite.gbrain-owner.lock sh -c 'set -e
if [ -e brain.pglite ]; then mv brain.pglite brain.pglite.pre-restore-$ts; fi
mv \"\$T/brain.pglite\" brain.pglite'
rmdir \"\$t\"
python3 - <<'PY'
import json, os
try:
    c = json.load(open('config.json'))
except Exception:
    c = {}
c.update(engine='pglite', database_path='$GBRAIN_DIR/brain.pglite',
         embedding_model='$rmodel', embedding_dimensions=$rdims)
json.dump(c, open('config.json.new', 'w'), indent=2)
os.replace('config.json.new', 'config.json')
PY" <"$snap/gbrain.tar.gz" >/dev/null 2>&1; then
    warn "restore: copying gbrain $(basename "$snap") into the sandbox failed"
    return 1
  fi
  want=$(manifest_get "$snap/manifest.json" pages)
  pages=$(gbrain_pages)
  if [ "$pages" != "$want" ]; then
    warn "restore: gbrain $(basename "$snap") restored but reads ${pages:-?} pages, expected ${want:-?}"
    return 1
  fi
  log "restore: gbrain from $(basename "$snap") ($pages pages)"
}

due() { # state-file minutes
  [ ! -f "$ROOT/state/$1" ] || [ -z "$(find "$ROOT/state/$1" -mmin -"$2" 2>/dev/null)" ]
}

cmd_tick() {
  local lock="${TMPDIR:-/tmp}/chad-memory-backup.lock" rc=0 d m
  find "$lock" -maxdepth 0 -mmin +180 -exec rmdir {} \; 2>/dev/null
  mkdir "$lock" 2>/dev/null || {
    log "another run holds the lock — skipped"
    return 0
  }
  trap 'rmdir "'"$lock"'" 2>/dev/null' RETURN
  mkdir -p "$ROOT/state"
  echo "[$(date -u +%FT%TZ)] tick"
  cmd_lancedb && touch "$ROOT/state/lancedb.checked" || rc=1
  d=$(newest gbrain)
  m=$([ -n "$d" ] && age_min "$d" || echo 999999)
  if [ "$m" -ge $((GBRAIN_EVERY_DAYS * 1440 - 90)) ] && [[ " $GBRAIN_HOURS " == *" $(date -u +%H | sed 's/^0//') "* ]]; then
    cmd_gbrain || rc=1
  fi
  if due offsite-last 1380; then cmd_offsite || rc=1; fi
  if due prune-last 1380; then cmd_prune || rc=1; fi
  return "$rc"
}

# Sourced by scripts/test_chad_memory_backup.sh: define only.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0
case "${1:-}" in
  tick) cmd_tick ;;
  lancedb) cmd_lancedb "${2:-}" ;;
  gbrain) cmd_gbrain ;;
  offsite) cmd_offsite ;;
  prune) cmd_prune "${2:-}" ;;
  status) cmd_status ;;
  restore-lancedb)
    shift
    cmd_restore_lancedb "$@"
    ;;
  restore-gbrain)
    shift
    cmd_restore_gbrain "$@"
    ;;
  *)
    grep '^#   chad-memory-backup.sh' "$0" | sed 's/^# *//'
    exit 2
    ;;
esac
