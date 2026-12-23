#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Read-only audit of what Chad is given as context and memory:
#
#   chad-memory-audit.sh audit            everything below
#   chad-memory-audit.sh bootstrap        startup workspace files: size, ~tokens, stock-template markers
#   chad-memory-audit.sh gbrain-dupes     gbrain chunk families stored more than once
#   chad-memory-audit.sh skills [--apply] skills/plugins listed in chad-context-prune.txt that are still on;
#                                         --apply turns them off (openclaw config; gateway restart applies)
#
# Prints names, sizes, counts and short hashes only, never file or memory text.
# Exit 1 when a problem is found (templates, duplicates, listed items still on).
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# Transport (px, pxi) and pod settings come from the backup script, which is sourceable.
# shellcheck source=chad-memory-backup.sh
. "$HERE/chad-memory-backup.sh"
PRUNE_LIST="${CHAD_CONTEXT_PRUNE_LIST:-$HERE/chad-context-prune.txt}"
log() { echo "[memory-audit] $*"; }
warn() { echo "[memory-audit] ! $*" >&2; }
WORKSPACE=/sandbox/.openclaw/workspace
# Files OpenClaw puts into every session's prompt.
BOOTSTRAP_FILES="AGENTS.md SOUL.md TOOLS.md IDENTITY.md USER.md HEARTBEAT.md MEMORY.md"

# Lines that only appear in OpenClaw's stock workspace templates.
# HEARTBEAT.md is left out on purpose: the stock empty file is how heartbeats are turned off.
# Not SOUL.md's "Want a sharper version? See [SOUL.md Personality Guide]" link:
# the real SOUL.md kept it, so it flagged a filled-in file. Stock SOUL.md has
# no other placeholder line; it is caught by the exact template match below.
TEMPLATE_MARKERS='Fill this in during your first conversation|_\(pick something you like\)_|Learn about the person you.re helping|^- \*\*Name:\*\*[[:space:]]*$|Camera names and locations|^- living-room → Main area|^### .*React Like a Human!|^## First Run$'
# OpenClaw's templates on the pod. It writes them into a workspace minus the
# front matter, which STRIP_FRONT_MATTER drops (as chad-backup-to-github does).
TEMPLATES="${CHAD_OPENCLAW_TEMPLATES:-/usr/local/lib/node_modules/openclaw/docs/reference/templates}"
STRIP_FRONT_MATTER='NR==1 && /^---/ {f=1; next} f && /^---/ {f=0; next} !f && (seen || NF) {seen=1; print}'

# template_hits FILE_TEXT_ON_STDIN -> number of stock-template lines.
template_hits() { grep -cE "$TEMPLATE_MARKERS" || true; }

# bootstrap_probe -> sh run in the sandbox. One line per bootstrap file:
# "<file> <bytes> <placeholder lines> <1 if it is the template, unchanged>",
# or "<file> -1 0 0" when the file is missing.
bootstrap_probe() {
  printf '%s' "cd $WORKSPACE && for f in $BOOTSTRAP_FILES; do [ -f \"\$f\" ] || { echo \"\$f -1 0 0\"; continue; }; t=\"$TEMPLATES/\$f\"; s=0; [ -r \"\$t\" ] && [ \"\$(awk '$STRIP_FRONT_MATTER' \"\$t\")\" = \"\$(cat \"\$f\")\" ] && s=1; printf '%s %s %s %s\n' \"\$f\" \"\$(wc -c <\"\$f\")\" \"\$(grep -cE '$TEMPLATE_MARKERS' \"\$f\" || true)\" \"\$s\"; done"
}

# is_stock FILE HITS SAME -> true when the file is still a stock template.
# HEARTBEAT.md is never stock: the template is how heartbeats are turned off.
is_stock() {
  [ "$1" = HEARTBEAT.md ] && return 1
  [ "${2:-0}" -gt 0 ] || [ "${3:-0}" = 1 ]
}

# chunk_families SLUGS_ON_STDIN -> "<family> <total> <count>" for slugs like <family>-chunk-0001-0313.
chunk_families() {
  sed -nE 's/^(.+)-chunk-[0-9]+-([0-9]+)$/\1 \2/p' | sort | uniq -c | awk '{print $2, $3, $1}'
}

# dupe_candidates FAMILIES_ON_STDIN -> pairs worth hashing:
#   "same <name> <total1> <total2>"   one name, two chunkings
#   "twin <name1> <name2> <total>"    two names, same chunk count
dupe_candidates() {
  awk '{ n[NR]=$1; t[NR]=$2 }
       END { for (i = 1; i <= NR; i++) for (j = i + 1; j <= NR; j++) {
               if (n[i] == n[j]) print "same", n[i], t[i], t[j];
               else if (t[i] == t[j]) print "twin", n[i], n[j], t[i] } }'
}

cmd_bootstrap() {
  local f bytes hits same total=0 bad=0 out
  out=$(px "$(bootstrap_probe)")
  [ -n "$out" ] || {
    warn "bootstrap: could not read $WORKSPACE"
    return 1
  }
  while read -r f bytes hits same; do
    if [ "$bytes" = -1 ]; then
      log "bootstrap: $f missing"
      continue
    fi
    total=$((total + bytes))
    if is_stock "$f" "$hits" "$same"; then
      bad=$((bad + 1))
      if [ "${same:-0}" = 1 ]; then
        log "bootstrap: $f ${bytes}B ~$((bytes / 4)) tokens — STOCK TEMPLATE (unchanged OpenClaw template)"
      else
        log "bootstrap: $f ${bytes}B ~$((bytes / 4)) tokens — STOCK TEMPLATE ($hits placeholder lines)"
      fi
    else
      log "bootstrap: $f ${bytes}B ~$((bytes / 4)) tokens"
    fi
  done <<<"$out"
  log "bootstrap: total ${total}B ~$((total / 4)) tokens in every session"
  [ "$bad" = 0 ]
}

cmd_gbrain_dupes() {
  local slugs fams cands kind a b c x y n found=0
  slugs=$(px "timeout 300 gbrain list --limit 100000 --json 2>/dev/null" \
    | python3 -c 'import json,sys
d=json.load(sys.stdin); r=d.get("pages",d.get("results",d)) if isinstance(d,dict) else d
print("\n".join(str(p.get("slug","")) for p in r))' 2>/dev/null)
  [ -n "$slugs" ] || {
    warn "gbrain-dupes: could not list pages"
    return 1
  }
  log "gbrain: $(wc -l <<<"$slugs" | tr -d ' ') pages"
  fams=$(chunk_families <<<"$slugs")
  cands=$(dupe_candidates <<<"$fams")
  while read -r kind a b c; do
    [ -n "$kind" ] || continue
    if [ "$kind" = same ]; then
      log "gbrain: '$a' is stored twice, as $b and as $c chunks"
      found=1
      continue
    fi
    # Two names with the same chunk count: compare three chunks by content hash.
    n=0
    for x in 0001 $(printf '%04d' $((10#$c / 2))) "$c"; do
      y=$(px "for s in $a-chunk-$x-$c $b-chunk-$x-$c; do timeout 60 gbrain get \"\$s\" 2>/dev/null | sed -n '/^---\$/,/^---\$/!p' | tr -s ' \n' | sha256sum | cut -c1-12; done" | sort -u | wc -l | tr -d ' ')
      [ "$y" = 1 ] && n=$((n + 1))
    done
    if [ "$n" = 3 ]; then
      log "gbrain: '$b' and '$a' hold the same $c chunks (3 of 3 sampled identical)"
      found=1
    fi
  done <<<"$cands"
  [ "$found" = 0 ] && log "gbrain: no duplicate chunk families"
  [ "$found" = 0 ]
}

# prune_items SECTION -> names listed under [SECTION] in the prune list.
prune_items() {
  awk -v want="[$1]" '/^[[:space:]]*(#|$)/ { next } /^\[/ { s = $1; next } s == want { print $1 }' "$PRUNE_LIST"
}

cmd_skills() {
  local apply="${1:-}" on name left=0 state
  state=$(px "python3 -c 'import json; c=json.load(open(\"$OPENCLAW_JSON\"))
for k,v in (c.get(\"skills\",{}).get(\"entries\") or {}).items(): print(\"skill\",k,v.get(\"enabled\",True))
for k,v in (c.get(\"plugins\",{}).get(\"entries\") or {}).items(): print(\"plugin\",k,v.get(\"enabled\",True))'")
  for name in $(prune_items skills); do
    on=$(awk -v n="$name" '$1=="skill" && $2==n {print $3}' <<<"$state")
    [ "$on" = False ] && continue
    left=$((left + 1))
    if [ "$apply" = --apply ]; then
      px "openclaw config set skills.entries.$name.enabled false >/dev/null 2>&1" && log "skills: turned off $name" || warn "skills: could not turn off $name"
    else
      log "skills: $name is on but listed as unused"
    fi
  done
  for name in $(prune_items plugins); do
    on=$(awk -v n="$name" '$1=="plugin" && $2==n {print $3}' <<<"$state")
    [ "$on" = False ] && continue
    left=$((left + 1))
    if [ "$apply" = --apply ]; then
      px "openclaw config set plugins.entries.$name.enabled false >/dev/null 2>&1" && log "plugins: turned off $name" || warn "plugins: could not turn off $name"
    else
      log "plugins: $name is on but listed as unused"
    fi
  done
  [ "$apply" = --apply ] && [ "$left" -gt 0 ] && log "restart the gateway (chad-ops restart-gateway) to apply"
  [ "$left" = 0 ] || [ "$apply" = --apply ]
}

cmd_audit() {
  local rc=0
  cmd_bootstrap || rc=1
  local mod db rows
  if mod=$(lancedb_module) && db=$(lancedb_path); then
    rows=$(pxi "node --input-type=module-typescript - '$mod' '$db'" <"$HERE/chad-memory/lancedb-manifest.mts" 2>/dev/null \
      | grep '^{' | tail -1 | python3 -c 'import json,sys; print(json.load(sys.stdin)["rows"])' 2>/dev/null)
    log "lancedb: ${rows:-?} rows (auto-recall injects only from these)"
    [ "${rows:-0}" = 0 ] && log "lancedb: empty: auto-recall has nothing to give and auto-capture has stored nothing"
  else
    log "lancedb: plugin path not found"
  fi
  cmd_gbrain_dupes || rc=1
  cmd_skills || rc=1
  return "$rc"
}

[ "${BASH_SOURCE[0]}" = "$0" ] || return 0
case "${1:-audit}" in
  audit) cmd_audit ;;
  bootstrap) cmd_bootstrap ;;
  gbrain-dupes) cmd_gbrain_dupes ;;
  skills) cmd_skills "${2:-}" ;;
  *)
    echo "usage: $0 audit|bootstrap|gbrain-dupes|skills [--apply]" >&2
    exit 2
    ;;
esac
