#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-gbrain-prune must read the whole date from a file name, remove only dated
# digest/feedback/prune-log files past the cutoff, and change none of them in a dry run.
# Runs the real script on a temporary workspace with a stub gbrain.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { # check LABEL STATUS
  if [ "$2" -eq 0 ]; then echo "  ok   $1"; else
    echo "  FAIL $1"
    fail=1
  fi
}

mkdir -p "$tmp/bin" "$tmp/ws/memory"
cat >"$tmp/bin/gbrain" <<'STUB'
#!/bin/sh
case "$1" in
  list) printf 'memory/2020-01-01 x\nmemory/2999-01-01 x\nchat/no-date x\nsystem/2020-01-01 x\n' ;;
  delete) echo "$2" >>"$GBRAIN_DELETED" ;;
esac
STUB
chmod +x "$tmp/bin/gbrain"

m="$tmp/ws/memory"
old=(dream-digest-2020-05-06.md feedback_tone_2020-05-06.md feedback_a-b_2020-05-06.md prune-log-2020-05-06.md)
keep=(dream-digest-2999-01-01.md feedback_tone_2999-01-01.md feedback_undated.md dream-digest-06.md 2020-05-06.md notes-2020-05-06.md)
for f in "${old[@]}" "${keep[@]}"; do echo x >"$m/$f"; done

sweep() { # sweep DRY_RUN
  env -u DRY_RUN -u HORIZON_LONG -u HORIZON_SHORT -u HORIZON_CHAT \
    PATH="$tmp/bin:$PATH" CHAD_WORKSPACE="$tmp/ws" GBRAIN_DELETED="$tmp/deleted" \
    bash "$here/chad-cron-wrappers/chad-gbrain-prune" "$1"
}
all_exist() { for f in "$@"; do [ -f "$m/$f" ] || return 1; done; }
none_exist() { for f in "$@"; do [ ! -e "$m/$f" ] || return 1; done; }

out="$(sweep 1)"
grep -q 'ws=0/4' <<<"$out"
check "dry run finds the 4 old files" $?
all_exist "${old[@]}" "${keep[@]}"
check "dry run removes nothing" $?
grep -qx none <<<"$(cat "$tmp/deleted" 2>/dev/null || echo none)"
check "dry run deletes no pages" $?

out="$(sweep 0)"
grep -q 'ws=4/4' <<<"$out"
check "sweep removes the 4 old files" $?
none_exist "${old[@]}"
check "old files are gone" $?
all_exist "${keep[@]}"
check "recent, undated and journal files stay" $?
cmp -s "$tmp/deleted" <(echo memory/2020-01-01)
check "only the old dated page is deleted" $?

exit "$fail"
