#!/bin/sh
# SPDX-License-Identifier: MIT
#
# 运行 wifi.manager 的离线逻辑测试。
#   UCODE=/path/to/ucode sh wifi-manager/tests/run.sh
#
# ucode 可执行文件需支持 -L（模块搜索路径）与 -F（从文件读入全局变量）。
# 在 OpenWrt 24.10 构建树中可用 build_dir 下的 ucode；也可用宿主编译版。

set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
UCODE=${UCODE:-ucode}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 测试模块搜索路径：桩模块 + 被测插件（以模块名 wifi_manager 暴露）
mkdir -p "$tmp/lib"
cp "$here/mock/fs.uc"    "$tmp/lib/fs.uc"
cp "$here/mock/uci.uc"   "$tmp/lib/uci.uc"
cp "$here/mock/ubus.uc"  "$tmp/lib/ubus.uc"
cp "$here/mock/digest.uc" "$tmp/lib/digest.uc"
cp "$here/mock/uloop.uc" "$tmp/lib/uloop.uc"
cp "$root/backend/rpcd/ucode/wifi.manager.uc" "$tmp/lib/wifi_manager.uc"

"$UCODE" -L "$tmp/lib" -F "fixtures=$here/fixtures/filogic-7981.json" "$here/run.uc"
