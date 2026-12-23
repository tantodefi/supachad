#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Runs the chad-specific test suites that the vitest projects don't reach:
# billing credit-metering, the operator allowlist security gate and identity
# handling, the premium escalation client, the host-side OpenWebUI scripts
# (model liveness, tiers, chat ingest), and the vault-migration env-first
# conformance guard.
# No pytest required (pydantic is the only dep, already in the OpenWebUI image);
# each python file is standalone-runnable. Also works under pytest.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
rc=0
run() {
  echo "=== $1 ==="
  shift
  "$@" || rc=1
  echo
}

run "billing credit-meter" python3 "$here/openwebui/functions/test_chad_rate_limit.py"
run "operator allowlist gate" python3 "$here/openwebui/test_chad_shim_allowlist.py"
run "shim identity" python3 "$here/openwebui/test_chad_shim_identity.py"
run "model liveness" python3 "$here/openwebui/test_nvidia_liveness.py"
run "model tiers" python3 "$here/openwebui/test_chad_tiers_apply.py"
run "chat ingest" python3 "$here/openwebui/test_chad_webui_ingest.py"
run "premium escalation client" python3 "$here/chad-cron-wrappers/test_chad_premium_client.py"
run "env-first conformance guard" bash "$here/test_chad_cred_env_first.sh"
run "gateway convergence respawn" bash "$here/test_gateway_convergence_respawn.sh"
run "gbrain runtime pins" bash "$here/test_chad_runtime_bins.sh"
run "memory-lancedb register" bash "$here/test_chad_memory_register.sh"
run "memory backups" bash "$here/test_chad_memory_backup.sh"
run "full backup paths" bash "$here/test_chad_full_backup_paths.sh"
run "memory backup manifest" node --test "$here/chad-memory/lancedb-manifest.test.mts"
run "memory and context audit" bash "$here/test_chad_memory_audit.sh"
run "container exec" bash "$here/test_chad_ops_container_exec.sh"
run "recover reliability" bash "$here/test_chad_recover_reliability.sh"
run "stock persona files" bash "$here/test_chad_persona_stock_guard.sh"
run "google reader MCP (reader)" node --test "$here/google-reader-mcp/test/reader.test.ts"
if [ -d "$here/google-reader-mcp/node_modules" ]; then
  run "google reader MCP (tools and auth)" node --test "$here/google-reader-mcp/test/server.test.ts"
fi
run "memory-lancedb capture and recall" node --test "$here/chad-memory/patch-plugin.test.mts"
run "memory-lancedb 2026.10 patch" node --test "$here/chad-memory/patch-plugin-split.test.mts"
run "workflow JSON and health checks" node --test "$here/chad-smithers/lib/coerce.test.js" "$here/chad-smithers/lib/health-checks.test.ts"
run "nightly brain sync" bash "$here/test_chad_gbrain_dream.sh"
run "weekly retention sweep" bash "$here/test_chad_gbrain_prune.sh"
run "mail check reports Proton failures" bash "$here/test_chad_mail_check_status.sh"
run "deploy mode drift" bash "$here/test_chad_deploy_modes.sh"
run "staging guards" bash "$here/test_chad_staging.sh"

echo "=================================="
[ "$rc" -eq 0 ] && echo "ALL CHAD SUITES PASSED" || echo "SOME CHAD SUITES FAILED"
exit "$rc"
