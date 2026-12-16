#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Restore test for Chad's memory backups, in STAGING only (never the live pod):
#
#   scripts/chad-staging.sh up
#   scripts/chad-memory-restore-test.sh [--offsite]
#   scripts/chad-staging.sh down
#
# Puts the newest LanceDB and gbrain snapshots into the staging sandbox and
# checks them against their manifests by row count, id hash and page count;
# no memory text is printed. --offsite tests the encrypted GitHub copy instead
# of the Mac copy: it downloads the newest release assets and decrypts them
# with the age identity kept in the macOS Keychain (item chad-memory-backup-age).
# Appends "<time> <kind> pass|fail <snapshot>" to restore-tests.log, which the
# retention prune reads so the last good copy is never deleted.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="${CHAD_MEMORY_BACKUP_DIR:-$HOME/.nemoclaw/backups/memory}"
STATE="${CHAD_STAGING_STATE:-$HOME/.nemoclaw/staging}"
NAME="$(cat "$STATE/name" 2>/dev/null || echo chad-next)"
REPO="${CHAD_MEMORY_BACKUP_REPO:-tantodefi/chad-memory-backups}"
KEYCHAIN_ITEM="${CHAD_MEMORY_BACKUP_KEYCHAIN_ITEM:-chad-memory-backup-age}"
offsite=""
[ "${1:-}" = --offsite ] && offsite=1

CONTAINER="$(docker ps --format '{{.Names}}' 2>/dev/null | grep -E "^openshell-default--${NAME}-" | head -1)"
case "$CONTAINER" in
  "")
    echo "no staging sandbox '$NAME' running — run scripts/chad-staging.sh up first" >&2
    exit 2
    ;;
esac
# The live pod runs in the k8s cluster container, never as openshell-default--*;
# refuse anyway if the name is the live one.
[ "$NAME" = chad ] && {
  echo "refusing: '$NAME' is the live sandbox name" >&2
  exit 2
}

export CHAD_SANDBOX_MODE=container CHAD_SANDBOX_CONTAINER="$CONTAINER" CHAD_MEMORY_BACKUP_DIR="$ROOT"
# shellcheck source=chad-memory-backup.sh
. "$HERE/chad-memory-backup.sh"

ts=$(date -u +%FT%TZ)
record() {
  echo "$ts $1 $2 $3" >>"$ROOT/restore-tests.log"
  echo "$1: $2 ($3)"
}

pick() { # kind -> snapshot dir (local, or downloaded and decrypted into a temp dir)
  local kind="$1" tok tag dir
  if [ -z "$offsite" ]; then
    newest "$kind"
    return
  fi
  tok=$(gh_token)
  tag=$(GH_TOKEN="$tok" gh api "repos/$REPO/releases?per_page=100" --jq "[.[].tag_name | select(startswith(\"$kind-\"))] | sort | last" 2>/dev/null)
  [ -n "$tag" ] && [ "$tag" != null ] || return 1
  dir="$WORK/${tag#"$kind"-}"
  mkdir -p "$dir"
  (cd "$dir" && GH_TOKEN="$tok" gh release download "$tag" -R "$REPO" -p "$kind.tar.gz.age" -p manifest.json >/dev/null 2>&1) || return 1
  age -d -i <(security find-generic-password -s "$KEYCHAIN_ITEM" -w) -o "$dir/$kind.tar.gz" "$dir/$kind.tar.gz.age" || return 1
  echo "$dir"
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
rc=0

# ── LanceDB ──
snap=$(pick lancedb)
if [ -z "$snap" ]; then
  record lancedb fail none
  rc=1
elif cmd_restore_lancedb "$snap"; then
  mod=$(lancedb_module)
  db=$(lancedb_path)
  got=$(pxi "node --input-type=module-typescript - '$mod' '$db'" <"$HERE/chad-memory/lancedb-manifest.mts" 2>/dev/null | grep '^{' | tail -1)
  want_rows=$(manifest_get "$snap/manifest.json" lancedb.rows)
  want_hash=$(manifest_get "$snap/manifest.json" lancedb.id_sha256)
  got_rows=$(printf '%s' "$got" | python3 -c 'import json,sys; print(json.load(sys.stdin)["rows"])' 2>/dev/null)
  got_hash=$(printf '%s' "$got" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id_sha256"])' 2>/dev/null)
  if [ -n "$want_hash" ] && [ "$got_rows" = "$want_rows" ] && [ "$got_hash" = "$want_hash" ]; then
    record lancedb pass "$(basename "$snap")"
  else
    record lancedb fail "$(basename "$snap")"
    echo "  rows ${got_rows:-?}/${want_rows:-?}, id hash $([ "$got_hash" = "$want_hash" ] && echo match || echo differs)"
    rc=1
  fi
else
  record lancedb fail "$(basename "$snap")"
  rc=1
fi

# ── gbrain ──
snap=$(pick gbrain)
if [ -z "$snap" ]; then
  record gbrain fail none
  rc=1
elif [ "$(sha "$snap/gbrain.tar.gz")" != "$(manifest_get "$snap/manifest.json" tar_sha256)" ] \
  || ! tar_only_under "$snap/gbrain.tar.gz" brain.pglite; then
  record gbrain fail "$(basename "$snap")"
  rc=1
else
  # Staging's own brain is moved aside, not deleted. The snapshot holds only
  # brain.pglite; a fresh sandbox has no config.json, so write live's (engine
  # and path, no keys) when it is missing.
  if ! pxi "set -e; cd $GBRAIN_DIR; pkill -f '^[^ ]*gbrain-bin .*serve' || true
if [ -e brain.pglite ]; then mv brain.pglite brain.pglite.pre-restore-test-\$(date +%s); fi
tar xzf -
[ -e config.json ] || printf '{\"engine\":\"pglite\",\"database_path\":\"%s/brain.pglite\"}\n' \"\$PWD\" >config.json" \
    <"$snap/gbrain.tar.gz" >"$WORK/unpack.err" 2>&1; then
    echo "  unpack failed:"
    tail -5 "$WORK/unpack.err" | sed 's/^/    /'
  fi
  pages=$(px "timeout 300 gbrain stats 2>/dev/null" | awk '/^Pages:/{print $2}')
  want=$(manifest_get "$snap/manifest.json" pages)
  if [ -n "$pages" ] && [ "$pages" = "$want" ]; then
    record gbrain pass "$(basename "$snap")"
  else
    record gbrain fail "$(basename "$snap")"
    echo "  pages ${pages:-?}/${want:-?}"
    rc=1
  fi
fi
exit "$rc"
