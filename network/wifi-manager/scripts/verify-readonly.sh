#!/bin/sh
# SPDX-License-Identifier: MIT
#
# 首轮只读验收脚本 —— 在目标设备（ZX7981PD/EP，OpenWrt 24.10.5）上执行。
# 目的：把 wifi.manager 的归一化结果与系统原始输出逐项对照，
#       证明字段假设成立；不写入任何配置。
#
# 用法：scp 到设备后 sh verify-readonly.sh [输出目录]
# 默认输出到 /tmp/wifi-manager-verify/

set -u

OUT=${1:-/tmp/wifi-manager-verify}
mkdir -p "$OUT"

say() { printf '\n=== %s ===\n' "$1"; }

say "环境"
{
	echo "uname: $(uname -a)"
	[ -f /etc/openwrt_release ] && cat /etc/openwrt_release
	echo "board: $(cat /tmp/sysinfo/board_name 2>/dev/null || echo unknown)"
	opkg list-installed 2>/dev/null | grep -E '^(wifi-manager|rpcd-mod-(iwinfo|ucode)|libiwinfo|iwinfo|ucode-mod-(ubus|uci|fs)|wpad|hostapd)' || true
} | tee "$OUT/00-env.txt"

say "驱动与硬件"
{
	ls /sys/class/ieee80211/ 2>/dev/null || echo "no ieee80211"
	iw dev 2>/dev/null || echo "iw not available"
} | tee "$OUT/01-phy.txt"

say "UCI wireless section 类型"
{
	uci show wireless 2>/dev/null | grep -E '=wifi-(device|iface)$'
} | tee "$OUT/02-uci-sections.txt"

say "network.wireless status（原始）"
ubus call network.wireless status > "$OUT/03-wireless-status.json" 2>&1
cat "$OUT/03-wireless-status.json"

say "iwinfo devices（原始）"
ubus call iwinfo devices > "$OUT/04-iwinfo-devices.json" 2>&1
cat "$OUT/04-iwinfo-devices.json"

say "iwinfo info（逐设备）"
: > "$OUT/05-iwinfo-info.txt"
for d in $(uci show wireless 2>/dev/null | sed -n 's/^wireless\.\([^.=]*\)\.\(device\|ifname\)=.*/\1/p' | sort -u); do
	echo "--- $d" >> "$OUT/05-iwinfo-info.txt"
	ubus call iwinfo info "{\"device\":\"$d\"}" >> "$OUT/05-iwinfo-info.txt" 2>&1
done
cat "$OUT/05-iwinfo-info.txt"

say "wifi.manager _probe"
ubus call wifi.manager _probe > "$OUT/10-probe.json" 2>&1
cat "$OUT/10-probe.json"

say "wifi.manager radios"
ubus call wifi.manager radios > "$OUT/11-radios.json" 2>&1
cat "$OUT/11-radios.json"

say "wifi.manager interfaces"
ubus call wifi.manager interfaces > "$OUT/12-interfaces.json" 2>&1
cat "$OUT/12-interfaces.json"

say "wifi.manager networks"
ubus call wifi.manager networks > "$OUT/13-networks.json" 2>&1
cat "$OUT/13-networks.json"

say "wifi.manager status"
ubus call wifi.manager status > "$OUT/14-status.json" 2>&1
cat "$OUT/14-status.json"

say "静态页面"
if command -v wget >/dev/null 2>&1; then
	wget -q -O /dev/null "http://127.0.0.1/wifi-manager/" && echo "HTTP OK" || echo "HTTP FAILED"
else
	echo "wget 不可用，跳过"
fi

say "完成"
echo "输出目录：$OUT"
echo "请把整个目录回传：不需要包含任何密码/密钥（本脚本不读取 wifi key）。"
