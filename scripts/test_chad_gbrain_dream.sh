#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-gbrain-dream against a stub gbrain that, like 0.60, refuses to replace an
# existing page without --force: the nightly sync must write every page, one
# command at a time, and must still start the embedding pass when it is needed.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else
  echo "  FAIL $1: got '$2', want '$3'"
  fail=1
fi; }

ws="$tmp/sandbox/.openclaw/workspace"
mkdir -p "$ws/memory" "$tmp/bin" "$tmp/pages" "$tmp/logs"
today="$(date -u +%F)"
for d in SOUL USER AGENTS MEMORY HEARTBEAT TOOLS EMAIL-POLICY IDENTITY; do echo "# $d new" >"$ws/$d.md"; done
echo "# $today" >"$ws/memory/$today.md"
echo '{"e":1}' >"$ws/memory/events-$today.jsonl"

cat >"$tmp/bin/gbrain" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$tmp/calls"
case "\$1" in
  put)
    mkdir "$tmp/busy" 2>/dev/null || echo overlap >>"$tmp/overlap"
    f="$tmp/pages/\$(echo "\$2" | tr / _)"
    if [ -e "\$f" ] && [[ " \$* " != *" --force "* ]]; then rmdir "$tmp/busy"; echo revision_required >&2; exit 1; fi
    cat >"\$f"; sleep 0.05; rmdir "$tmp/busy" 2>/dev/null ;;
  stats) printf 'Pages: 10\nChunks: 100\nEmbedded: %s\n' "\${EMBEDDED:-100}" ;;
esac
EOF
printf '#!/bin/sh\nshift\nexec "$@"\n' >"$tmp/bin/timeout"
printf '#!/bin/sh\necho distill >>"%s/calls"\n' "$tmp" >"$tmp/bin/chad-dream-distill"
printf '#!/bin/sh\necho "%s/memory/%s.md"\n' "$ws" "$today" >"$tmp/bin/ensure"
chmod +x "$tmp"/bin/*
sed -e "s#/sandbox/#$tmp/sandbox/#g" -e "s#/usr/local/bin/chad-ensure-today-memory#$tmp/bin/ensure#" \
  -e "s#/tmp/chad-#$tmp/logs/chad-#g" "$here/chad-cron-wrappers/chad-gbrain-dream" >"$tmp/dream"

wait_chain() { # the detached distill → embed → links chain
  for _ in $(seq 50); do
    grep -q '^extract links' "$tmp/calls" && return
    sleep 0.1
  done
}

# The pages exist already, as they do every night but the first.
for d in soul user agents memory heartbeat tools email-policy identity; do echo old >"$tmp/pages/system_$d"; done
PATH="$tmp/bin:$PATH" EMBEDDED=100 bash "$tmp/dream" >"$tmp/out" 2>&1
check "the run succeeds" "$?" 0
j="$ws/memory/$today.md"
check "no page is refused" "$(grep -c 'FAILED: ' "$j")" 0
check "all ten pages are written" "$(grep -cE '^  ok: (system|memory|events)/' "$j")" 10
check "an existing page gets the new text" "$(cat "$tmp/pages/system_soul")" "# SOUL new"
check "writes never overlap" "$(cat "$tmp/overlap" 2>/dev/null)" ""

wait_chain # or its tail would land in the next run's call log

# Below 95% embedded: the note is written whole and the catch-up still starts.
: >"$tmp/calls"
PATH="$tmp/bin:$PATH" EMBEDDED=10 bash "$tmp/dream" >"$tmp/out" 2>&1
check "a run with stale embeddings succeeds" "$?" 0
wait_chain
check "it names the embed log" "$(grep -c '^- Embed log: .*chad-gbrain-embed-' "$ws/memory/feedback_embed_staleness_$today.md")" 1
check "and starts embed --stale" "$(grep -c '^embed --stale' "$tmp/calls")" 1
exit "$fail"
