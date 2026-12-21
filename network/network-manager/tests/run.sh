#!/bin/sh
# SPDX-License-Identifier: MIT
# Offline tests for network-manager.
#   UCODE=/path/to/ucode sh network-manager/tests/run.sh
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
UCODE=${UCODE:-ucode}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/lib"
cp "$here/mock/fs.uc" "$tmp/lib/fs.uc"
cp "$here/mock/uci.uc" "$tmp/lib/uci.uc"
cp "$here/mock/digest.uc" "$tmp/lib/digest.uc"
cp "$root/backend/rpcd/ucode/network.manager.uc" "$tmp/lib/network_manager.uc"

"$UCODE" -L "$tmp/lib" -F "fixtures=$here/fixtures/lan.json" "$here/run.uc"
