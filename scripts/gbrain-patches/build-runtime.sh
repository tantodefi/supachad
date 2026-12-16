#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# Build Chad's gbrain runtime from the pins in runtime.lock:
#   gbrain-lib.tgz  upstream gbrain at GBRAIN_COMMIT + ./*.patch, bun-installed
#                   with its frozen lockfile; extracts to /usr/local/lib/gbrain
#   gbrain-bin      official bun GBRAIN_BUN_VERSION (runs gbrain's cli.ts)
#   bun             official bun BUN_VERSION (/usr/local/bin/bun)
# Every download is checked against a sha256 in runtime.lock.
#
# Usage: build-runtime.sh [OUT_DIR]   (default ~/.nemoclaw/cache/runtime-bins-build)
# It never writes the live cache. To use the build, copy the three files into
# ~/.nemoclaw/cache/runtime-bins (keep the old ones) and run chad-ops runtime-bins.
# Needs: git, curl, unzip, shasum, docker (pulls GBRAIN_BUILD_IMAGE, network).
# Env: CHAD_GBRAIN_ARCH (default aarch64; only aarch64 has pins today).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=runtime.lock
. "$HERE/runtime.lock"
ARCH="${CHAD_GBRAIN_ARCH:-aarch64}"
OUT="${1:-$HOME/.nemoclaw/cache/runtime-bins-build}"

die() {
  echo "build-runtime: $*" >&2
  exit 1
}
pin() { # $1 variable name prefix → value for $ARCH, or die
  local v="${1}_${ARCH}"
  [ -n "${!v:-}" ] || die "no $v pin in runtime.lock"
  printf '%s' "${!v}"
}
sha() { shasum -a 256 "$1" | awk '{print $1}'; }

case "$ARCH" in
  aarch64) PLATFORM=linux/arm64 ;;
  x64) PLATFORM=linux/amd64 ;;
  *) die "unknown arch $ARCH" ;;
esac

WORK="$(mktemp -d "${TMPDIR:-/tmp}/gbrain-runtime-XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

fetch_bun() { # $1 version, $2 zip sha var prefix, $3 binary sha var prefix, $4 out path
  local zip="$WORK/bun-$1.zip"
  curl -fsSL -o "$zip" "https://github.com/oven-sh/bun/releases/download/bun-v$1/bun-linux-$ARCH.zip"
  [ "$(sha "$zip")" = "$(pin "$2")" ] || die "bun $1 zip sha256 mismatch"
  unzip -q -o "$zip" -d "$WORK/bun-$1"
  [ "$(sha "$WORK/bun-$1/bun-linux-$ARCH/bun")" = "$(pin "$3")" ] || die "bun $1 binary sha256 mismatch"
  install -m 755 "$WORK/bun-$1/bun-linux-$ARCH/bun" "$4"
}

echo "==> bun $GBRAIN_BUN_VERSION (gbrain-bin) and $BUN_VERSION (bun)"
mkdir -p "$WORK/bin"
fetch_bun "$GBRAIN_BUN_VERSION" GBRAIN_BUN_ZIP_SHA256 GBRAIN_BUN_SHA256 "$WORK/bin/gbrain-bin"
fetch_bun "$BUN_VERSION" BUN_ZIP_SHA256 BUN_SHA256 "$WORK/bin/bun"

echo "==> gbrain $GBRAIN_TAG ($GBRAIN_COMMIT)"
SRC="$WORK/gbrain/node_modules/gbrain"
mkdir -p "$WORK/gbrain/node_modules"
git clone -q --filter=blob:none --no-checkout "$GBRAIN_REPO" "$SRC"
git -C "$SRC" checkout -q "$GBRAIN_COMMIT"
[ "$(git -C "$SRC" rev-parse HEAD)" = "$GBRAIN_COMMIT" ] || die "checkout is not $GBRAIN_COMMIT"
[ "$(git -C "$SRC" rev-parse "refs/tags/$GBRAIN_TAG^{commit}" 2>/dev/null)" = "$GBRAIN_COMMIT" ] \
  || die "tag $GBRAIN_TAG does not point at $GBRAIN_COMMIT"
for p in "$HERE"/*.patch; do
  [ -e "$p" ] || continue
  echo "    patch $(basename "$p")"
  git -C "$SRC" apply "$p"
done
v=$(sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "$SRC/package.json" | head -1)
[ "$v" = "$GBRAIN_VERSION" ] || die "package.json says $v, runtime.lock says $GBRAIN_VERSION"
rm -rf "$SRC/.git"
printf '{"name":"gbrain-runtime","private":true,"dependencies":{"gbrain":"%s"}}\n' "$GBRAIN_VERSION" >"$WORK/gbrain/package.json"

echo "==> bun install --frozen-lockfile --production ($PLATFORM, $GBRAIN_BUILD_IMAGE)"
docker run --rm --platform "$PLATFORM" \
  -v "$WORK/gbrain:/usr/local/lib/gbrain" -v "$WORK/bin/gbrain-bin:/opt/bun:ro" \
  -w /usr/local/lib/gbrain/node_modules/gbrain -e HOME=/tmp \
  "$GBRAIN_BUILD_IMAGE" /opt/bun install --frozen-lockfile --production

echo "==> smoke test: gbrain --version"
got=$(docker run --rm --platform "$PLATFORM" \
  -v "$WORK/gbrain:/usr/local/lib/gbrain:ro" -v "$WORK/bin/gbrain-bin:/opt/bun:ro" -e HOME=/tmp \
  "$GBRAIN_BUILD_IMAGE" /opt/bun /usr/local/lib/gbrain/node_modules/gbrain/src/cli.ts --version 2>&1 | tail -1)
[ "$got" = "gbrain $GBRAIN_VERSION" ] || die "smoke test printed: $got"

mkdir -p "$OUT"
# root-owned, no macOS metadata: the sandbox user must not own the library.
COPYFILE_DISABLE=1 tar --uid 0 --gid 0 --uname root --gname root --no-xattrs \
  -czf "$OUT/gbrain-lib.tgz" -C "$WORK" gbrain
install -m 755 "$WORK/bin/gbrain-bin" "$OUT/gbrain-bin"
install -m 755 "$WORK/bin/bun" "$OUT/bun"
(cd "$OUT" && shasum -a 256 gbrain-lib.tgz >gbrain-lib.tgz.sha256)
echo "==> built gbrain $GBRAIN_VERSION runtime in $OUT"
