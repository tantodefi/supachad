#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-expansion-backup.sh against fake Mac and drive folders: a dry run changes
# nothing, retention keeps what it should, and nothing leaves the Mac without a
# verified copy on the drive. age, Keychain, Docker and mount are stubs.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else
  echo "  FAIL $1: got '$2', want '$3'"
  fail=1
fi; }
there() { [ -e "$1" ] && echo yes || echo no; }

mkdir -p "$tmp/bin"
cat >"$tmp/bin/age" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = -d ]; then
  [ -z "${BAD_AGE:-}" ] || exit 1
  cat "$4"
else cat >"$4"; fi
STUB
printf '#!/bin/sh\necho age1fake\n' >"$tmp/bin/age-keygen"
printf '#!/bin/sh\necho fake-key\n' >"$tmp/bin/security"
printf '#!/bin/sh\nexit 0\n' >"$tmp/bin/osascript"
cat >"$tmp/bin/mounted" <<'STUB'
#!/bin/sh
[ -n "${UNPLUGGED:-}" ] || echo "/dev/fake on $EXPANSION_DRIVE (exfat)"
STUB
# Runs the script's real backup code against the fake webui.db.
cat >"$tmp/bin/docker" <<'STUB'
#!/usr/bin/env bash
[ -z "${NO_DOCKER:-}" ] || exit 1
sed "s#/app/backend/data#$CHAD_WEBUI_DATA#" | python3 -
STUB
chmod +x "$tmp"/bin/*

export PATH="$tmp/bin:$PATH" TMPDIR="$tmp"
export CHAD_NEMOCLAW_HOME="$tmp/nemo" EXPANSION_DRIVE="$tmp/drive" EXPANSION_MOUNT_CMD="$tmp/bin/mounted"
export CHAD_WEBUI_DATA="$tmp/nemo/openwebui/data"
B="$tmp/nemo/backups" D="$tmp/drive"
run() { bash "$here/chad-expansion-backup.sh" "$@" 2>&1; }
age_days() { python3 -c 'import os,sys,time; t=time.time()-86400*float(sys.argv[1]); [os.utime(p,(t,t)) for p in sys.argv[2:]]' "$@"; }
state() { (cd "$tmp" && find nemo drive -exec ls -ld {} + | awk '{print $1,$5,$NF}' && find nemo drive -type f -exec cksum {} +) | LC_ALL=C sort; }

seed() {
  rm -rf "$tmp/nemo" "$tmp/drive"
  mkdir -p "$B/memory/gbrain/20260101T000000Z" "$B/memory/lancedb" "$B/openshell-bin" "$D/chad-backups/full" "$D/chad-archive" "$CHAD_WEBUI_DATA"
  echo age1fake >"$B/memory/age-recipient.txt"
  local n
  for n in 20260101 20260102 20260103 20260104 20260105; do
    mkdir -p "$B/full/${n}T000000Z"
    echo "$n" >"$B/full/${n}T000000Z/sandbox.tgz"
  done
  # The third passed; the two newest have not been tested.
  echo "2026-01-03T01:00:00Z full pass 20260103T000000Z" >"$B/full/restore-tests.log"
  mkdir -p "$B/full/20260101T010000Z.failed" "$B/full/20260105T010000Z.failed" "$B/old-change" "$B/new-change"
  echo x >"$B/old-change/f"
  echo x >"$B/new-change/f"
  mkdir -p "$tmp/nemo/gateways/8088/rebuild-backups/chad-next" "$tmp/nemo/state/gbrain-upgrade-backup-20251124" "$tmp/nemo/openwebui/backups"
  echo x >"$tmp/nemo/openwebui/backups/webui-before.db"
  for n in 1 2 3 4 5; do
    echo "$n" >"$CHAD_WEBUI_DATA/webui.db.bak-$n"
    age_days "$((n * 20))" "$CHAD_WEBUI_DATA/webui.db.bak-$n"
  done
  touch "$CHAD_WEBUI_DATA/webui.db.bak-5-wal"
  python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute("create table t(x)"); c.execute("insert into t values(42)"); c.commit()' "$CHAD_WEBUI_DATA/webui.db"
  echo half >"$D/chad-backups/full/20251201T000000Z.tar.age.partial"
  age_days 40 "$D/chad-backups/full/20251201T000000Z.tar.age.partial" "$B/openshell-bin" "$B/old-change" \
    "$B/full/20260101T010000Z.failed" "$tmp/nemo/gateways/8088/rebuild-backups/chad-next" \
    "$tmp/nemo/state/gbrain-upgrade-backup-20251124" "$tmp/nemo/openwebui/backups/webui-before.db"
}

echo "dry run"
seed
before=$(state)
out=$(run --dry-run)
check "exits 0" "$?" 0
check "changes nothing on the Mac or the drive" "$([ "$(state)" = "$before" ] && echo same)" same
check "leaves .partial files alone but lists them" "$(there "$D/chad-backups/full/20251201T000000Z.tar.age.partial") $(echo "$out" | grep -c 'would delete \[drive\].*partial')" "yes 1"
check "lists fulls that are not on the drive yet as deletable after the copy" "$(echo "$out" | grep -c 'would delete \[mac\] .*full/2026010[12]T000000Z ')" 2
check "leaves no temp files" "$(find "$tmp" -maxdepth 1 -name 'expbk.*' | wc -l | tr -d ' ')" 0
check "rejects an unknown flag instead of running" "$(
  run --dryrun >/dev/null
  echo $?
) $([ "$(state)" = "$before" ] && echo same)" "2 same"
planned=$(echo "$out" | sed -n 's/.*would delete \[[a-z]*\] \(.*\) ([0-9.]* MB).*/\1/p' | LC_ALL=C sort)

echo "real run"
out=$(run)
check "exits 0" "$?" 0
check "deletes exactly what the dry run listed" "$(echo "$out" | sed -n 's/.*deleted \[[a-z]*\] \(.*\) ([0-9.]* MB).*/\1/p' | LC_ALL=C sort)" "$planned"
check "fulls: newest 2 and the newest that passed" "$(find "$B/full" -maxdepth 1 -name '*Z' -exec basename {} \; | sort | tr '\n' ' ')" "20260103T000000Z 20260104T000000Z 20260105T000000Z "
check "every full is on the drive" "$(find "$D/chad-backups/full" -name '*.tar.age' | wc -l | tr -d ' ')" 5
check "failed folders: old one gone, new one kept" "$(there "$B/full/20260101T010000Z.failed") $(there "$B/full/20260105T010000Z.failed")" "no yes"
check "pre-change: old one moved, new one and openshell-bin kept" "$(there "$B/old-change") $(there "$D/chad-archive/old-change.tar.age") $(there "$B/new-change") $(there "$B/openshell-bin")" "no yes yes yes"
check "older backup folders moved" "$(find "$D/chad-archive" -name 'gateways_8088_rebuild-backups_chad-next*' -o -name 'state_gbrain*' -o -name 'openwebui_backups_*' | wc -l | tr -d ' ')" 3
check "webui.db.bak: newest 3 kept, older ones moved" "$(find "$CHAD_WEBUI_DATA" -name 'webui.db.bak*' -exec basename {} \; | sort | tr '\n' ' ')" "webui.db.bak-1 webui.db.bak-2 webui.db.bak-3 "
check "a -wal file is archived with its database" "$(tar tf "$D/chad-archive/webui.db.bak-5.tar.age" | sort | tr '\n' ' ')" "webui.db.bak-5 webui.db.bak-5-wal "
snap=$(find "$B/webui" -name webui.db.gz)
gzip -dc "$snap" >"$tmp/restored.db"
check "webui.db copy opens and has its rows" "$(python3 -c 'import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute("select x from t").fetchone()[0])' "$tmp/restored.db")" 42
check "webui.db copy is private and on the drive" "$(find "$B/webui" -mindepth 1 -perm +077 2>/dev/null | wc -l | tr -d ' ') $(find "$D/chad-backups/webui" -name '*.tar.age' | wc -l | tr -d ' ')" "0 1"
check "memory snapshots are never deleted here" "$(there "$B/memory/gbrain/20260101T000000Z")" yes
run >/dev/null
check "one webui.db copy a day" "$(find "$B/webui" -name webui.db.gz | wc -l | tr -d ' ')" 1

echo "failures"
seed
before=$(find "$B/full" "$B/old-change" "$CHAD_WEBUI_DATA" -name '*Z' -o -name 'webui.db.bak*' -o -name old-change | sort)
BAD_AGE=1 run >/dev/null
check "a copy that does not verify fails the run" "$?" 1
check "and nothing without a copy leaves the Mac" "$(find "$B/full" "$B/old-change" "$CHAD_WEBUI_DATA" -name '*Z' -o -name 'webui.db.bak*' -o -name old-change | sort)" "$before"
seed
rm "$B/full/restore-tests.log"
run >/dev/null
check "no passing restore test: every full stays" "$(find "$B/full" -name '*Z' | wc -l | tr -d ' ')" 5
seed
before=$(find "$B" "$D" ! -path '*/webui*' | sort)
UNPLUGGED=1 run >/dev/null
check "drive unplugged: webui.db is copied, nothing else changes" "$(find "$B/webui" -name webui.db.gz | wc -l | tr -d ' ') $([ "$(find "$B" "$D" ! -path '*/webui*' | sort)" = "$before" ] && echo same)" "1 same"
seed
NO_DOCKER=1 run >/dev/null
check "webui.db copy fails loudly and leaves no half copy" "$? $(find "$B/webui" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')" "1 0"

echo "retention over time"
seed
mkdir -p "$B/webui" "$D/chad-backups/webui"
python3 - "$B/webui" "$D/chad-backups" <<'PY'
import datetime, os, sys
day = datetime.date(2026, 3, 1)
for i in range(60):
    n = (day - datetime.timedelta(days=i)).strftime("%Y%m%dT000000Z")
    os.makedirs(f"{sys.argv[1]}/{n}")
    open(f"{sys.argv[2]}/webui/{n}.tar.age", "w").close()
for i in range(400):
    n = (day - datetime.timedelta(days=i)).strftime("%Y%m%dT120000Z")
    open(f"{sys.argv[2]}/full/{n}.tar.age", "w").close()
PY
run >/dev/null
kept=$(find "$B/webui" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')
check "webui: 7 daily and 4 weekly on the Mac" "$([ "$kept" -ge 8 ] && [ "$kept" -le 11 ] && echo ok || echo "$kept")" ok
check "webui: newest 30 on the drive" "$(find "$D/chad-backups/webui" -name '*.age' | wc -l | tr -d ' ')" 30
kept=$(find "$D/chad-backups/full" -name '*.age' | wc -l | tr -d ' ')
check "full: 12 newest, then weekly and monthly on the drive" "$([ "$kept" -ge 24 ] && [ "$kept" -le 36 ] && echo ok || echo "$kept")" ok
check "full: reaches back about a year" "$(find "$D/chad-backups/full" -name '20250[34]*' | wc -l | tr -d ' ')" 1

[ "$fail" = 0 ] && echo "PASS chad-expansion-backup" || {
  echo "FAIL chad-expansion-backup"
  exit 1
}
