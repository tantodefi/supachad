#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Build memory-lancedb.tgz for container sandboxes (OpenClaw 2026.10+), where
# memory-lancedb is a separate npm package and LanceDB's native library is not
# installed. `npm ci` from lancedb-runtime/package-lock.json, so every package
# is checked against its committed integrity. No install scripts run.
#
# Usage: build-runtime.sh [OUT_DIR]   (default ~/.nemoclaw/cache/runtime-bins-build)
# Writes memory-lancedb.tgz (extracts to memory-lancedb/, root-owned) and
# memory-lancedb.tgz.sha256. It never writes the live cache: copy both into
# ~/.nemoclaw/cache/runtime-bins, then `chad-ops memory-register` installs it
# to /usr/local/lib/chad-plugins/memory-lancedb.
# Needs docker (pulls BUILD_IMAGE, reaches registry.npmjs.org).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${1:-$HOME/.nemoclaw/cache/runtime-bins-build}"
# The sandbox's base image (Dockerfile.base), so the native package matches its libc.
BUILD_IMAGE="node:24.22.1-trixie-slim@sha256:43b9ba1142b8dcf33fa8f922ca1be85714adc444e0586c7cf7726daaeabc1bea"
PLUGIN_VERSION=2026.10.5

die() {
  echo "build-runtime: $*" >&2
  exit 1
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/memory-lancedb-XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/memory-lancedb"
cp "$HERE/lancedb-runtime/package.json" "$HERE/lancedb-runtime/package-lock.json" "$WORK/memory-lancedb/"

echo "==> npm ci (linux/arm64, $BUILD_IMAGE)"
docker run --rm --platform linux/arm64 -v "$WORK/memory-lancedb:/w" -w /w -e HOME=/tmp \
  -e npm_config_update_notifier=false "$BUILD_IMAGE" \
  npm ci --omit=optional --omit=dev --legacy-peer-deps --ignore-scripts --no-audit --no-fund

echo "==> check the install"
M="$WORK/memory-lancedb/node_modules"
v=$(sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "$M/@openclaw/memory-lancedb/package.json" | head -1)
[ "$v" = "$PLUGIN_VERSION" ] || die "memory-lancedb is $v, want $PLUGIN_VERSION"
[ -f "$M/@lancedb/lancedb-linux-arm64-gnu/lancedb.linux-arm64-gnu.node" ] || die "LanceDB native library missing"
[ -f "$M/@openclaw/memory-lancedb/dist/embeddings.js" ] || die "plugin layout changed: no dist/embeddings.js"
# The plugin's own patch must still fit this version (it is applied in the sandbox).
cp -R "$M/@openclaw/memory-lancedb/dist" "$WORK/dist-check"
MEMORY_PLUGIN_DIR="$WORK/dist-check" python3 "$HERE/patch-plugin.py" >/dev/null || die "patch-plugin.py does not fit this plugin version"

mkdir -p "$OUT"
COPYFILE_DISABLE=1 tar --uid 0 --gid 0 --uname root --gname root --no-xattrs \
  -czf "$OUT/memory-lancedb.tgz" -C "$WORK" memory-lancedb
(cd "$OUT" && shasum -a 256 memory-lancedb.tgz >memory-lancedb.tgz.sha256)
echo "==> built memory-lancedb $PLUGIN_VERSION in $OUT"
