#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Back up Chad's workspace state to GitHub (chad-state) from the host, every 6h via
# launchd (dev.nemoclaw.chad-backup). Deterministic on purpose: the in-pod
# workspace-backup cron asked the LLM to run the wrapper, and from 2026-10-25 it
# refused most runs (memory auto-recall injected old cron entries it treated as
# untrusted) — 2 of 12 runs backed up. The pod's /sandbox has no PVC, so a missed
# backup is lost state on the next pod recreate.
#
# Runs chad-backup-to-github in the foreground over ssh so the exit code is real.
# Logs to ~/.nemoclaw/openwebui/chad-backup.log; `chad-ops.sh doctor` checks freshness.

set -uo pipefail

ts() { date -u +%FT%TZ; }
echo "[$(ts)] backup start"
# Brain pre-export outside Landlock (gbrain >= 0.60 export needs open("/"),
# which the sandbox denies). kubectl exec + su sandbox keeps file ownership
# right. Skips when the brain is unchanged since the last stamped backup;
# chad-backup-to-github falls back to its own export if this fails.
docker exec "${CHAD_DOCKER_HOST:-openshell-cluster-nemoclaw}" kubectl exec -n "${CHAD_K8S_NS:-openshell}" "${CHAD_POD:-chad}" -- \
  su sandbox -s /bin/sh -c '
d=/sandbox/.gbrain-export-backup; stamp=/sandbox/.openclaw-data/state/brain-export.stamp
if [ -f "$stamp" ] && [ -z "$(find /sandbox/.gbrain -newer "$stamp" -type f \( -path "*/base/*" -o -name config.json \) -print -quit 2>/dev/null)" ]; then
  echo "[pre-export] brain unchanged — skipped"; exit 0
fi
rm -rf "$d"
if HOME=/sandbox timeout 900 gbrain export --dir "$d" >/dev/null 2>&1; then
  touch "$d/.preexport-ok"; echo "[pre-export] $(find "$d" -name "*.md" | wc -l) pages"
else
  rm -rf "$d"; echo "[pre-export] FAILED — backup will try in-sandbox export"
fi' </dev/null 2>&1 | grep -viE 'UNDICI|trace-warnings'
ssh -n -o ConnectTimeout=15 -o ServerAliveInterval=30 -o ServerAliveCountMax=4 openshell-chad \
  '/usr/local/bin/chad-backup-to-github' >/tmp/chad-backup-host.$$ 2>&1
rc=$?
grep -vE '^\[backup\]   (skip|ok):' /tmp/chad-backup-host.$$ | tail -15
rm -f /tmp/chad-backup-host.$$
if [ "$rc" -eq 0 ]; then
  echo "[$(ts)] backup ok"
else
  echo "[$(ts)] backup FAILED (exit $rc)"
  command -v moshi-hook >/dev/null && moshi-hook notify --error --source chad-backup --title "Chad backup failed" \
    "chad-backup-to-github exit $rc — see ~/.nemoclaw/openwebui/chad-backup.log" >/dev/null 2>&1
fi
exit "$rc"
