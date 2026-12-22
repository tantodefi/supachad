#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-memory-backup.sh with the pod replaced by a local /sandbox tree: what is
# copied, what is refused, retention, and when status calls a backup overdue.
# shellcheck disable=SC2034,SC2317,SC2329 # used by the code under test
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else
  echo "  FAIL $1: got '$2', want '$3'"
  fail=1
fi; }

export CHAD_MEMORY_BACKUP_DIR="$tmp/backups" TMPDIR="$tmp/"
# shellcheck source=chad-memory-backup.sh
. "$here/chad-memory-backup.sh"
ROOT="$tmp/backups"
SB="$tmp/sandbox"
# The "pod": the same commands, run locally against $SB.
px() { sh -c "${1//\/sandbox/$SB}" </dev/null; }
pxi() { sh -c "${1//\/sandbox/$SB}"; }
lancedb_module() { :; } # no LanceDB library here: manifest stays {}
log() { :; }
warn() { :; }

mkdir -p "$SB/.openclaw" "$SB/.openclaw-data/memory/lancedb/memories.lance/data" "$SB/.openclaw-data/credentials"
echo '{"plugins":{"entries":{"memory-lancedb":{"config":{"dbPath":"/sandbox/.openclaw-data/memory/lancedb"}}}}}' >"$SB/.openclaw/openclaw.json"
echo v1 >"$SB/.openclaw-data/memory/lancedb/memories.lance/data/a.lance"
echo secret >"$SB/.openclaw-data/credentials/token"

# ── lancedb ──
check "dbPath is read from openclaw.json" "$(lancedb_path)" /sandbox/.openclaw-data/memory/lancedb
cmd_lancedb
snaps() { find "$ROOT/lancedb" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' '; }
check "a first run takes a snapshot" "$(snaps)" 1
d=$(newest lancedb)
check "the snapshot holds only the LanceDB tree" "$(tar tzf "$d/lancedb.tar.gz" | grep -cv '^lancedb/')" 0
check "and no credentials" "$(tar tzf "$d/lancedb.tar.gz" | grep -c credentials)" 0
check "the manifest records the tar hash" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["tar_sha256"])' "$d/manifest.json")" "$(shasum -a 256 "$d/lancedb.tar.gz" | cut -c1-64)"
check "files are private to the user" "$(stat -f '%Lp' "$d/lancedb.tar.gz")" 600
cmd_lancedb
check "an unchanged LanceDB is skipped" "$(snaps)" 1
sleep 1
echo v2 >"$SB/.openclaw-data/memory/lancedb/memories.lance/data/b.lance"
cmd_lancedb
check "a change takes a new snapshot" "$(snaps)" 2

# A dbPath that would reach outside /sandbox, or into a shell, is refused.
echo '{"plugins":{"entries":{"memory-lancedb":{"config":{"dbPath":"/sandbox/x; rm -rf ~"}}}}}' >"$SB/.openclaw/openclaw.json"
check "an unsafe dbPath is refused" "$(lancedb_path >/dev/null && echo used || echo refused)" refused
echo '{"plugins":{"entries":{"memory-lancedb":{"config":{"dbPath":"/sandbox/../etc"}}}}}' >"$SB/.openclaw/openclaw.json"
check "a dbPath with .. is refused" "$(lancedb_path >/dev/null && echo used || echo refused)" refused

# A tar that carries anything beside the expected tree is refused.
mkdir -p "$tmp/t/lancedb" "$tmp/t/credentials"
touch "$tmp/t/lancedb/x" "$tmp/t/credentials/y"
tar czf "$tmp/good.tgz" -C "$tmp/t" lancedb
tar czf "$tmp/bad.tgz" -C "$tmp/t" lancedb credentials
check "tar under the tree passes" "$(tar_only_under "$tmp/good.tgz" lancedb && echo pass || echo refuse)" pass
check "tar with extra paths is refused" "$(tar_only_under "$tmp/bad.tgz" lancedb && echo pass || echo refuse)" refuse

# ── gbrain cold copy ──
mkdir -p "$SB/.gbrain/brain.pglite/base" && echo pg >"$SB/.gbrain/brain.pglite/base/1"
: >"$SB/.gbrain/brain.pglite.gbrain-owner.lock"
echo '{"k":"v"}' >"$SB/.gbrain/config.json"
if command -v flock >/dev/null; then
  cmd_gbrain
  d=$(newest gbrain)
  check "gbrain copy holds only brain.pglite" "$(tar tzf "$d/gbrain.tar.gz" | grep -cv '^brain.pglite')" 0
else
  echo "  skip gbrain copy (no flock on this host; the pod has it)"
fi

# The serve lookup must not match the shell running it (its command line
# holds the pattern): that shell would kill itself.
pat=$(sed -n "s/.*pgrep -f '\([^']*\)'.*/\1/p" "$here/chad-memory-backup.sh" | head -1)
# A shell whose own command line names gbrain-bin and serve, as the real one does.
self=$(sh -c "pgrep -f '$pat'; : /usr/local/bin/gbrain-bin cli.ts serve" | wc -l | tr -d ' ')
check "serve lookup cannot match its own shell" "$self" 0
check "restore test uses the same anchored lookup" "$(grep -cF "pkill -f '$pat'" "$here/chad-memory-restore-test.sh")" 1

# ── retention ──
names=$(
  for h in 00 01 02 03; do echo "20261216T${h}0000Z"; done
  for day in 10 11 12 13 14 15; do echo "202612${day}T120000Z"; done
  printf '%s\n' 20261101T120000Z 20261001T120000Z
)
kept=$(printf '%s\n' "$names" | keep_set 2 3 2 | tr '\n' ' ')
check "keeps newest hourly, then one per day and per month" "$kept" "20261101T120000Z 20261214T120000Z 20261215T120000Z 20261216T020000Z 20261216T030000Z "
mkdir -p "$ROOT/gbrain"
for n in 20261101T120000Z 20261108T120000Z 20261115T120000Z; do mkdir -p "$ROOT/gbrain/$n"; done
echo "20261201T000000Z gbrain pass 20261101T120000Z" >"$ROOT/restore-tests.log"
KEEP_GBRAIN_WEEKLY=1
prune_local gbrain 1 0 0
check "prune keeps the newest and the last restore-tested copy" "$(find "$ROOT/gbrain" -mindepth 1 -maxdepth 1 -name '202611*' -exec basename {} \; | sort | tr '\n' ' ')" "20261101T120000Z 20261115T120000Z "

# ── offsite refuses to upload without encryption ──
rm -rf "$ROOT/gbrain"
command -v flock >/dev/null && cmd_gbrain
PATH_SAVE=$PATH
age() { return 0; }
check "no recipient: no upload" "$(cmd_offsite 2>/dev/null && echo uploaded || echo skipped)" skipped
echo "age1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq" >"$ROOT/age-recipient.txt"
uploads="$tmp/uploads"
: >"$uploads"
age() { cp "${@: -1}" "$4"; } # age -r R -o OUT IN
upload_asset() { echo "$1 $3" >>"$uploads"; }
cmd_offsite >/dev/null
check "each kind's newest snapshot is uploaded encrypted" "$(grep -c '\.tar\.gz\.age$' "$uploads")" "$(command -v flock >/dev/null && echo 2 || echo 1)"
check "plaintext tars are never uploaded" "$(grep -c '\.tar\.gz$' "$uploads")" 0
: >"$uploads"
cmd_offsite >/dev/null
check "an uploaded snapshot is not sent again" "$(wc -l <"$uploads" | tr -d ' ')" 0
PATH=$PATH_SAVE

# ── restore ──
rm -rf "$ROOT/lancedb" "$ROOT/state/lancedb.fingerprint"
echo '{"plugins":{"entries":{"memory-lancedb":{"config":{"dbPath":"/sandbox/.openclaw/memory/lancedb"}}}}}' >"$SB/.openclaw/openclaw.json"
mkdir -p "$SB/.openclaw/memory/lancedb/memories.lance/data"
echo kept >"$SB/.openclaw/memory/lancedb/memories.lance/data/old.lance"
cmd_lancedb >/dev/null
snap=$(newest lancedb)
ROWS=0
lancedb_rows() { echo "$ROWS"; }
echo empty >"$SB/.openclaw/memory/lancedb/memories.lance/data/old.lance"
ROWS=5
check "--if-empty leaves a table with rows alone" "$(cmd_restore_lancedb --if-empty && cat "$SB/.openclaw/memory/lancedb/memories.lance/data/old.lance")" empty
ROWS=0
cmd_restore_lancedb --if-empty
check "an empty table is restored from the snapshot" "$(cat "$SB/.openclaw/memory/lancedb/memories.lance/data/old.lance")" kept
check "the table it replaced is kept aside, not deleted" "$(find "$SB/.openclaw/memory" -maxdepth 1 -name 'lancedb.pre-restore-*' | wc -l | tr -d ' ')" 1
check "no restore temp dir is left" "$(find "$SB/.openclaw/memory" -maxdepth 1 -name '.restore.*' | wc -l | tr -d ' ')" 0
echo tampered >>"$snap/lancedb.tar.gz"
check "a snapshot that fails its hash is refused" "$(cmd_restore_lancedb "$snap" && echo restored || echo refused)" refused
rm -rf "$ROOT/lancedb"
check "no snapshot: restore fails, not succeeds" "$(cmd_restore_lancedb --if-empty && echo restored || echo failed)" failed

# ── status ──
rm -rf "$ROOT/lancedb" "$ROOT/gbrain" "$ROOT/state/lancedb.checked"
check "no snapshots: overdue" "$(cmd_status >/dev/null && echo fresh || echo overdue)" overdue
mkdir -p "$ROOT/lancedb/$(date -u +%Y%m%dT%H%M%SZ)" "$ROOT/gbrain/$(date -u +%Y%m%dT%H%M%SZ)"
check "fresh snapshots: fresh" "$(cmd_status >/dev/null && echo fresh || echo overdue)" fresh
rm -rf "$ROOT/gbrain"
mkdir -p "$ROOT/gbrain/20200101T000000Z"
check "an old gbrain copy: overdue" "$(cmd_status >/dev/null && echo fresh || echo overdue)" overdue

# ── an empty LanceDB is named, not hidden behind "fresh" (2026-12-19..22) ──
rm -rf "$ROOT/lancedb" "$ROOT/gbrain"
mkdir -p "$ROOT/gbrain/$(stamp)"
snapdir="$ROOT/lancedb/$(stamp)"
mkdir -p "$snapdir"
write_manifest "$snapdir" lancedb lancedb='{"rows": 0, "tables": 0}'
check "status names an empty store" "$(cmd_status | grep -c 'lancedb:.*EMPTY (0 memories)')" 1
check "an empty store is still a fresh backup" "$(cmd_status >/dev/null && echo fresh || echo overdue)" fresh
write_manifest "$snapdir" lancedb lancedb='{"rows": 12, "tables": 1}'
check "a store with rows is not called empty" "$(cmd_status | grep -c EMPTY)" 0
write_manifest "$snapdir" lancedb
check "a manifest without rows is not called empty" "$(cmd_status | grep -c EMPTY)" 0
echo '{"plugins":{"entries":{"memory-lancedb":{"config":{"dbPath":"/sandbox/.openclaw/memory/lancedb"}}}}}' >"$SB/.openclaw/openclaw.json"
rm -rf "$SB/.openclaw/memory/lancedb"
mkdir -p "$SB/.openclaw/memory/lancedb"
lancedb_fingerprint "$(lancedb_path)" >"$ROOT/state/lancedb.fingerprint"
write_manifest "$snapdir" lancedb lancedb='{"rows": 0, "tables": 0}'
log() { echo "[memory-backup] $*"; } # these two read the message
check "the hourly run says the store is still empty" "$(cmd_lancedb 2>&1 | grep -c 'still empty (0 memories)')" 1
write_manifest "$snapdir" lancedb lancedb='{"rows": 3, "tables": 1}'
check "an unchanged store with rows is just skipped" "$(cmd_lancedb 2>&1 | grep -c 'unchanged since the last snapshot')" 1
log() { :; }

# ── doctor's embedding verdict (chad-ops embed_verdict) ──
eval "$(sed -n '/^embed_verdict() {/,/^}/p' "$here/chad-ops.sh")"
check "a 200 is ok" "$(embed_verdict 200 '{}')" ok
check "NVIDIA's detail is reported" "$(embed_verdict 400 '{"status":400,"detail":"DEGRADED function cannot be invoked"}')" "HTTP 400: DEGRADED function cannot be invoked"
check "an OpenAI-style error is reported" "$(embed_verdict 401 '{"error":{"message":"bad key"}}')" "HTTP 401: bad key"
check "no answer at all is reported" "$(embed_verdict '' '')" "HTTP none: no detail"
check "a failed call returns non-zero" "$(embed_verdict 500 x >/dev/null && echo zero || echo nonzero)" nonzero

# ── recover restores LanceDB before registering the plugin ──
order=$(sed -n '/^cmd_recover() {/,/^}/p' "$here/chad-ops.sh" | grep -nE '^  cmd_memory_(restore|register)' | cut -d: -f1 | tr '\n' ' ')
read -r first second <<<"$order"
check "recover: memory-restore runs before memory-register" "$([ "${first:-0}" -lt "${second:-0}" ] && echo yes || echo no)" yes

# ── restore-gbrain, with the pod's flock/timeout/gbrain stubbed ──
rm -rf "$ROOT/gbrain" "$SB/.gbrain" "$ROOT/lancedb"
mkdir -p "$tmp/bin" "$SB/.gbrain/brain.pglite"
# shellcheck disable=SC2016 # expands in the stub
printf '#!/bin/sh\n[ "$1" = -w ] && shift 2\nshift\nexec "$@"\n' >"$tmp/bin/flock"
printf '#!/bin/sh\nshift\nexec "$@"\n' >"$tmp/bin/timeout"
cat >"$tmp/bin/gbrain" <<EOF
#!/bin/sh
echo "Pages:     \$(cat "$SB/.gbrain/brain.pglite/pages" 2>/dev/null || echo \${NOPAGES:-0})"
EOF
chmod +x "$tmp"/bin/*
oldpath="$PATH"
PATH="$tmp/bin:$PATH"
echo '{"engine":"pglite","database_path":"/x","keep":1}' >"$SB/.gbrain/config.json"

check "an empty brain is not kept as a snapshot" "$(cmd_gbrain && echo kept || echo refused)" refused
check "and leaves nothing behind" "$(find "$ROOT/gbrain" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" 0

# A snapshot records the embedder its vectors came from (2026-12-22: NVIDIA → OpenRouter).
echo 4 >"$SB/.gbrain/brain.pglite/pages"
echo '{"engine":"pglite","embedding_model":"openrouter:openai/text-embedding-3-small","embedding_dimensions":1536}' >"$SB/.gbrain/config.json"
cmd_gbrain >/dev/null
rec=$(newest gbrain)
check "a snapshot records its embedder" "$(manifest_get "$rec/manifest.json" embedding_model) $(manifest_get "$rec/manifest.json" embedding_dimensions)" "openrouter:openai/text-embedding-3-small 1536"
rm -rf "$ROOT/gbrain" "$SB/.gbrain/brain.pglite/pages"
echo '{"engine":"pglite","database_path":"/x","keep":1}' >"$SB/.gbrain/config.json"

mksnap() { # name pages
  mkdir -p "$ROOT/gbrain/$1" "$tmp/s/brain.pglite"
  echo "$2" >"$tmp/s/brain.pglite/pages"
  tar czf "$ROOT/gbrain/$1/gbrain.tar.gz" -C "$tmp/s" brain.pglite
  write_manifest "$ROOT/gbrain/$1" gbrain pages="$2" tar_sha256="\"$(sha "$ROOT/gbrain/$1/gbrain.tar.gz")\""
}
mksnap 20261201T000000Z 7
mksnap 20261208T000000Z 0
cmd_restore_gbrain --if-empty
check "the newest snapshot with pages is restored" "$(cat "$SB/.gbrain/brain.pglite/pages" 2>/dev/null)" 7
check "the brain it replaced is kept" "$(find "$SB/.gbrain" -maxdepth 1 -name 'brain.pglite.pre-restore-*' | wc -l | tr -d ' ')" 1
check "config.json names the embedder and keeps other keys" \
  "$(python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); print(c["embedding_model"], c["embedding_dimensions"], c["keep"])' "$SB/.gbrain/config.json")" \
  "nvidia:nvidia/nemotron-3.5-embed-1b 1536 1"
check "no staging folder is left" "$(find "$SB/.gbrain" -maxdepth 1 -name '.restore.*' | wc -l | tr -d ' ')" 0

echo 9 >"$SB/.gbrain/brain.pglite/pages"
cmd_restore_gbrain --if-empty
check "a brain with pages is left alone" "$(cat "$SB/.gbrain/brain.pglite/pages")" 9
rm "$SB/.gbrain/brain.pglite/pages"
check "an unreadable page count is left alone" "$(NOPAGES=x cmd_restore_gbrain --if-empty && echo restored || echo refused)" refused
# GitHub unreachable during recover: nothing ran gbrain init, so there is no brain.
rm -rf "$SB/.gbrain"
NOPAGES=x cmd_restore_gbrain --if-empty
check "a missing brain is restored too" "$(cat "$SB/.gbrain/brain.pglite/pages" 2>/dev/null)" 7
check "and its config names the embedder" "$(grep -c nemotron-3.5-embed-1b "$SB/.gbrain/config.json" 2>/dev/null)" 1
# A snapshot that names its embedder is restored under that embedder, not nemotron.
rm -rf "$SB/.gbrain"
mksnap 20261222T000000Z 11
write_manifest "$ROOT/gbrain/20261222T000000Z" gbrain pages=11 tar_sha256="\"$(sha "$ROOT/gbrain/20261222T000000Z/gbrain.tar.gz")\"" \
  embedding_model='"openrouter:openai/text-embedding-3-small"' embedding_dimensions=1536
NOPAGES=x cmd_restore_gbrain --if-empty
check "a restore uses the snapshot's own embedder" \
  "$(python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); print(c["embedding_model"], c["embedding_dimensions"])' "$SB/.gbrain/config.json")" \
  "openrouter:openai/text-embedding-3-small 1536"
write_manifest "$ROOT/gbrain/20261222T000000Z" gbrain pages=11 tar_sha256="\"$(sha "$ROOT/gbrain/20261222T000000Z/gbrain.tar.gz")\"" \
  embedding_model="\"x'; rm -rf /\"" embedding_dimensions=1536
check "an unusable embedder name is refused" "$(cmd_restore_gbrain "$ROOT/gbrain/20261222T000000Z" && echo restored || echo refused)" refused
rm -rf "$ROOT/gbrain/20261222T000000Z"
rm -rf "$SB/.gbrain"
NOPAGES=x cmd_restore_gbrain --if-empty
rm -f "$SB/.gbrain/brain.pglite/pages"
echo junk >>"$ROOT/gbrain/20261201T000000Z/gbrain.tar.gz"
check "a snapshot that fails its hash is refused" "$(cmd_restore_gbrain --if-empty && echo restored || echo refused)" refused
PATH="$oldpath"

# ── restore-lancedb on a wiped openclaw.json, which has no dbPath yet ──
rm -rf "$SB/.openclaw-data/memory"
echo '{"plugins":{}}' >"$SB/.openclaw/openclaw.json"
mkdir -p "$tmp/l/lancedb" "$ROOT/lancedb/20261201T000000Z"
echo rows >"$tmp/l/lancedb/x"
tar czf "$ROOT/lancedb/20261201T000000Z/lancedb.tar.gz" -C "$tmp/l" lancedb
write_manifest "$ROOT/lancedb/20261201T000000Z" lancedb top='"lancedb"' tar_sha256="\"$(sha "$ROOT/lancedb/20261201T000000Z/lancedb.tar.gz")\""
cmd_restore_lancedb --if-empty
check "LanceDB is restored to the default path" "$(cat "$SB/.openclaw-data/memory/lancedb/x" 2>/dev/null)" rows
echo '{"dbPath":"/sandbox/../etc"}' >"$SB/.openclaw/openclaw.json"
check "an unsafe dbPath is still refused" "$(cmd_restore_lancedb --if-empty && echo restored || echo refused)" refused

# ── LanceDB snapshots carry their embedder; a restore refuses another one (2026-12-22) ──
lj() { printf '{"plugins":{"entries":{"memory-lancedb":{"config":{"dbPath":"/sandbox/.openclaw-data/memory/lancedb","embedding":{"model":"%s"}}}}}}\n' "$1" >"$SB/.openclaw/openclaw.json"; }
lj openai/text-embedding-3-small
rm -rf "$ROOT/lancedb" "$ROOT/state/lancedb.fingerprint" "$SB/.openclaw-data/memory"
mkdir -p "$SB/.openclaw-data/memory/lancedb/memories.lance"
echo v >"$SB/.openclaw-data/memory/lancedb/memories.lance/x"
cmd_lancedb >/dev/null
s1=$(newest lancedb)
check "a LanceDB snapshot records its embedder" "$(manifest_get "$s1/manifest.json" embedding_model)" openai/text-embedding-3-small
lj nvidia/nemotron-3.5-embed-1b
check "a snapshot from another embedder is refused" "$(cmd_restore_lancedb "$s1" && echo restored || echo refused)" refused
lj openai/text-embedding-3-small
check "a snapshot from the same embedder is restored" "$(cmd_restore_lancedb "$s1" && echo restored || echo refused)" restored
write_manifest "$s1" lancedb top='"lancedb"' tar_sha256="\"$(sha "$s1/lancedb.tar.gz")\""
lj nvidia/nemotron-3.5-embed-1b
check "a snapshot that names no embedder is let through" "$(cmd_restore_lancedb "$s1" && echo restored || echo refused)" restored

exit "$fail"
