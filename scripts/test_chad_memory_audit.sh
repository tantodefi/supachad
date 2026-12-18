#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
# Offline tests for chad-memory-audit.sh: template detection, duplicate chunk
# families, and the prune list. No pod, no network.
# check() evals its quoted condition later, so the fixtures look unused and $ stays unexpanded on purpose.
# shellcheck disable=SC2016,SC2034
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=chad-memory-audit.sh
. "$here/chad-memory-audit.sh"
fails=0
check() { if eval "$2"; then echo "  ok   $1"; else
  echo "  FAIL $1"
  fails=$((fails + 1))
fi; }

stock_identity=$'# IDENTITY.md - Who Am I?\n\n_Fill this in during your first conversation. Make it yours._\n\n- **Name:**\n  _(pick something you like)_\n'
stock_user=$'# USER.md\n\n_Learn about the person you\'re helping. Update this as you go._\n\n- **Name:**\n- **Timezone:**\n'
tuned=$'# USER.md\n\n- **Name:** Sam\n- **Timezone:** America/Regina\n\nPrefers short answers.\n'
check "stock IDENTITY template is flagged" '[ "$(template_hits <<<"$stock_identity")" -ge 2 ]'
check "stock USER template is flagged" '[ "$(template_hits <<<"$stock_user")" -ge 2 ]'
stock_soul=$'# SOUL.md - Who You Are\n\nWant a sharper version? See [SOUL.md Personality Guide](/concepts/soul).\n'
stock_agents=$'# AGENTS.md\n\n## First Run\n\n### 😊 React Like a Human!\n'
stock_heartbeat=$'# Keep this file empty (or with only comments) to skip heartbeat API calls.\n'
check "stock SOUL template is flagged" '[ "$(template_hits <<<"$stock_soul")" -ge 1 ]'
check "stock AGENTS template is flagged" '[ "$(template_hits <<<"$stock_agents")" -ge 2 ]'
check "an empty HEARTBEAT (heartbeats off) is not flagged" '[ "$(template_hits <<<"$stock_heartbeat")" = 0 ]'
check "a filled-in file is not flagged" '[ "$(template_hits <<<"$tuned")" = 0 ]'

slugs=$(
  for i in $(seq -w 1 313); do
    echo "book-a-chunk-0$i-0313"
    echo "book-b-chunk-0$i-0313"
  done
  for i in $(seq -w 1 1030); do printf 'book-a-chunk-%04d-1030\n' "$((10#$i))"; done
  for i in $(seq -w 1 677); do printf 'book-c-chunk-%04d-0677\n' "$((10#$i))"; done
  echo chat/2026-12-16-abc
  echo memory/2026-12-16
)
fams=$(chunk_families <<<"$slugs")
check "families counted" 'grep -qx "book-a 0313 313" <<<"$fams" && grep -qx "book-a 1030 1030" <<<"$fams" && grep -qx "book-c 0677 677" <<<"$fams"'
check "non-chunk pages ignored" '! grep -q "chat\|memory" <<<"$fams"'
cands=$(dupe_candidates <<<"$fams")
check "one book in two chunkings" 'grep -qx "same book-a 0313 1030" <<<"$cands" || grep -qx "same book-a 1030 0313" <<<"$cands"'
check "two names with one chunk count" 'grep -qx "twin book-a book-b 0313" <<<"$cands"'
check "a unique book is no candidate" '! grep -q "book-c" <<<"$cands"'

list=$(mktemp)
printf '# c\n[skills]\nweather\n\nskill-creator  # unused\n[plugins]\ntalk-voice\n' >"$list"
check "prune list: skills section" '[ "$(PRUNE_LIST=$list prune_items skills | tr "\n" " ")" = "weather skill-creator " ]'
check "prune list: plugins section" '[ "$(PRUNE_LIST=$list prune_items plugins)" = talk-voice ]'
check "shipped prune list keeps what wrappers use" '! grep -qxE "device-pair|acpx|acp-router|memory-lancedb|brave" <(prune_items skills; prune_items plugins)'
rm -f "$list"

[ "$fails" = 0 ] && echo "PASS chad-memory-audit" || {
  echo "FAIL chad-memory-audit ($fails)"
  exit 1
}
