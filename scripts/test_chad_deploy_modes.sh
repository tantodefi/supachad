#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
# SPDX-License-Identifier: Apache-2.0
#
# chad-deploy.sh with the pod replaced by a local folder behind a fake ssh:
# a file whose content matches but whose mode does not (a lost executable bit)
# must count as drift in --verify and be repaired by --push.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else
  echo "  FAIL $1: got '$2', want '$3'"
  fail=1
fi; }

# Fake pod: ssh runs the remote command locally; docker is absent.
mkdir -p "$tmp/bin" "$tmp/pod"
cat >"$tmp/bin/ssh" <<'EOF'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in
    -n) shift ;;
    -o) shift 2 ;;
    *) break ;;
  esac
done
shift # host
[ "$#" -eq 0 ] && exit 0
exec sh -c "$*"
EOF
cat >"$tmp/bin/docker" <<'EOF'
#!/bin/sh
exit 1
EOF
# GNU "stat -c %a" on macOS too.
if ! stat -c %a / >/dev/null 2>&1; then
  cat >"$tmp/bin/stat" <<'EOF'
#!/bin/sh
[ "$1" = "-c" ] && [ "$2" = "%a" ] && exec /usr/bin/stat -f %Lp "$3"
exec /usr/bin/stat "$@"
EOF
fi
if ! command -v md5sum >/dev/null 2>&1; then
  cat >"$tmp/bin/md5sum" <<'EOF'
#!/bin/sh
printf '%s  %s\n' "$(md5 -q "$1")" "$1"
EOF
fi
chmod 755 "$tmp/bin"/*
export PATH="$tmp/bin:$PATH"

src_rel="scripts/test_chad_deploy_modes.sh"
dst="$tmp/pod/tool"
printf '%s\t%s\t755\tssh\n' "$src_rel" "$dst" >"$tmp/manifest.txt"
export CHAD_MANIFEST="$tmp/manifest.txt"
deploy() {
  bash "$here/chad-deploy.sh" "$@" >"$tmp/out" 2>&1
  echo $?
}

cp "$here/test_chad_deploy_modes.sh" "$dst"
chmod 755 "$dst"
check "matching content and mode verifies" "$(deploy --verify)" 0

chmod 644 "$dst"
check "lost executable bit fails verify" "$(deploy --verify)" 1
check "verify names the mode drift" "$(grep -c 'mode drift: want=755  pod=644' "$tmp/out")" 1

check "push repairs the mode" "$(deploy --push)" 0
check "pod file is executable again" "$(stat -c %a "$dst")" 755
check "verify is clean after push" "$(deploy --verify)" 0

rm -f "$dst"
check "absent file fails verify" "$(deploy --verify)" 1
check "push installs an absent file" "$(deploy --push)" 0
check "installed with the manifest mode" "$(stat -c %a "$dst")" 755

[ "$fail" -eq 0 ] && echo "PASS chad-deploy mode drift" || echo "FAIL chad-deploy mode drift"
exit "$fail"
