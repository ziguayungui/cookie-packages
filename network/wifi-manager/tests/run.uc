#!/usr/bin/ucode
// SPDX-License-Identifier: MIT
//
// wifi.manager 归一化逻辑的离线测试（桩数据，不访问真实系统）。
// 目的：在真机核对之前，先固定 section 关联、可关联性判定与状态汇总的行为。
//
// 运行：sh wifi-manager/tests/run.sh   （需要 ucode 可执行文件）

'use strict';

let fails = 0;
let passes = 0;

function ok(cond, name) {
	if (cond) {
		passes++;
		printf('  PASS  %s\n', name);
	}
	else {
		fails++;
		printf('  FAIL  %s\n', name);
	}
}

function find(list, pred) {
	/* ucode 的 for-in 对数组迭代的是值本身 */
	for (let v in list)
		if (pred(v))
			return v;

	return null;
}

// 载入被测插件（把 wifi.manager.uc 以模块名 wifi_manager 提供）
let plugin = require('wifi_manager');
let api = plugin['wifi.manager'];

ok(type(api) == 'object', '插件返回 wifi.manager 对象');

// 受 rpcd 调用的 req 形状：args / info / defer / reply / error
function invoke(method, args) {
	let captured = { value: null, error: null };
	let req = {
		args: args ?? {},
		info: { acl: {}, object: { name: 'wifi.manager' }, method: method },
		defer: function() { return { 'mock.deferred': true }; },
		reply: function(o) { captured.value = o; },
		error: function(code, msg) { captured.error = { code: code, msg: msg }; }
	};

	api[method].call(req);
	return captured;
}

printf('\n[radios]\n');
let r = invoke('radios');

ok(r.error == null, 'radios 未报错');
ok(length(r.value.radios) == 2, '识别 2 个 wifi-device');
ok(r.value.status_ok == true, 'runtime status 可用');
ok(length(r.value.iwinfo_devices) == 2, 'iwinfo devices 响应被归一化为数组');

let r0 = find(r.value.radios, x => x.name == 'radio0');
ok(r0 != null, '包含 radio0');
ok(length(r0.interfaces) == 2, 'radio0 关联 2 个 wifi-iface');
ok(r0.runtime.up == true, 'radio0 运行时 up');
ok(r0.runtime.bss_count == 2, 'radio0 运行时 BSS 数 = 2');
ok(r0.channel == '1', 'radio0 配置信道来自 UCI');
ok(r0.mode == 'ax' && r0.width == 20, 'Radio 返回派生的模式和通信宽度');

printf('\n[interfaces]\n');
let i = invoke('interfaces');

ok(i.error == null, 'interfaces 未报错');
ok(length(i.value.interfaces) == 3, '识别 3 个 wifi-iface');

let home = find(i.value.interfaces, x => x.section == 'default_radio0');
ok(home != null, '包含 default_radio0');
ok(home.runtime != null, '按 section 命中运行时对象');
ok(home.runtime.ifname == 'phy0-ap0', 'ifname 来自运行时而非猜测');
ok(home.runtime.stations == 2, 'station 计数正确');
ok(home.key_present == true, '报告 key 是否存在');
ok(home.encryption == 'sae-mixed', '加密方式来自 UCI');
ok(type(home.network) == 'array' && length(home.network) == 1 && home.network[0] == 'lan', '单个 network 字符串归一化为数组');
ok(home['key'] == null, '不回传明文密码');

let guest = find(i.value.interfaces, x => x.section == 'guest0');
ok(guest.disabled == true, '停用接口标记为 disabled');
ok(guest.runtime.stations == 0, '空 station 列表计 0');

printf('\n[_probe 脱敏]\n');
let probe_ok = invoke('_probe');
ok(probe_ok.error == null, '_probe 正常返回');
ok(index(sprintf('%J', probe_ok.value), 'secret-value') < 0, '_probe 不包含 Wi-Fi 明文密码');
ok(probe_ok.value.wireless_status.data.radio0.interfaces[0].config.key == '[redacted]', '_probe 的 key 字段被替换为占位符');

printf('\n[networks 可关联性]\n');
let n = invoke('networks');
ok(n.error == null, 'networks 未报错');

function verdict(name) {
	let e = find(n.value.networks, x => x.name == name);
	return e ? e.eligibility : 'missing';
}

ok(verdict('loopback') == 'deny', 'loopback 拒绝');
ok(verdict('lan') == 'allow', 'lan 允许');
ok(verdict('wan') == 'deny', 'wan 拒绝');
ok(verdict('wan6') == 'deny', 'wan6 拒绝');
ok(verdict('wg0') == 'deny', 'wireguard 接口拒绝（非本地二层）');
ok(verdict('guest') == 'allow', 'guest 因已被现有无线接口使用而允许');
ok(verdict('iot') == 'unknown', '无法判定时为 unknown（前端应禁选）');

let wan = find(n.value.networks, x => x.name == 'wan');
ok(length(wan.reasons) > 0, '拒绝时给出原因');

printf('\n[status]\n');
let s = invoke('status');
ok(s.error == null, 'status 未报错');
ok(length(s.value.radios) == 2, '状态汇总 2 个 radio');
let s0 = find(s.value.radios, x => x.name == 'radio0');
ok(length(s0.interfaces) == 2, '状态汇总含每接口');
ok(s0.interfaces[0].section != null && s0.interfaces[0].ifname != null, '接口含 section 与 ifname');

printf('\n[capabilities]\n');
let caps = invoke('capabilities', { radio: 'radio0' });
ok(caps.error == null && caps.value.ok == true, 'capabilities 成功');
ok(caps.value.ifname == 'phy0-ap0', 'capabilities 使用运行接口查询');
ok(length(caps.value.htmodes) == 4, 'capabilities 返回 htmodes');
ok(length(caps.value.channels) == 3, 'capabilities 返回 freqlist 信道');
ok(length(caps.value.txpowers) == 4, 'capabilities 返回 txpowerlist');
ok(length(caps.value.countries) == 3, 'capabilities 返回 countrylist');
ok(caps.value.country_names.CN == 'China', 'capabilities 返回国家名称');
ok(caps.value.max_ap_interfaces == 16, 'capabilities 返回每 Radio 最大接口数 16');
ok(caps.value.driver_max_ap_interfaces == 16 && caps.value.max_ap_interfaces_source == 'driver', '每 Radio 上限来自 iw phy 能力');
let savedIw = global.mockIwPhyInfo;
global.mockIwPhyInfo = '';
let fallbackCaps = invoke('capabilities', { radio: 'radio0' });
ok(fallbackCaps.value.max_ap_interfaces == 16 && fallbackCaps.value.max_ap_interfaces_source == 'fallback', 'iw 查询失败时回退 16 个上限');
global.mockIwPhyInfo = savedIw;
ok(caps.value.band == '2g', 'capabilities 返回 band');
let axMode = find(caps.value.modes, m => m.id == 'ax');
ok(axMode != null && axMode.label == '11g/n/ax' && length(axMode.widths) == 2, 'capabilities 返回 11g/n/ax 模式与宽度');
let legacyMode = find(caps.value.modes, m => m.id == 'legacy');
ok(legacyMode != null && length(legacyMode.widths) == 1 && legacyMode.widths[0] == 20, 'capabilities 返回 legacy 20 MHz');

printf('
[信道扫描]
');
let scan = invoke('scan_nearby', { radio: 'radio0' });
ok(scan.error == null && scan.value.ok == true, 'scan_nearby 成功');
ok(scan.value.radio == 'radio0' && scan.value.ifname == 'phy0-ap0', 'scan_nearby 返回 Radio 和接口');
ok(length(scan.value.results) == 3, 'scan_nearby 返回邻居 BSSID');
ok(scan.value.results[0].width == 20, '2.4G no-secondary 邻居宽度为 20');
ok(scan.value.results[1].width == 40, '2.4G secondary above 邻居宽度为 40');
ok(scan.value.channel_counts['1'] == 1 && scan.value.channel_counts['11'] == 1, 'scan_nearby 汇总信道计数');
let badScan = invoke('scan_nearby', { radio: 'missing' });
ok(badScan.value.code == 'radio_not_found', 'scan_nearby 拒绝不存在 Radio');

printf('\n[写入前校验]\n');
let badssid = invoke('create_interface', { base_revision: 'x', device: 'radio0', ssid: '', network: 'lan', encryption: 'psk2', key: '12345678', hidden: false, disabled: false });
ok(badssid.value.code == 'invalid_ssid', '拒绝空 SSID');
let badkey = invoke('create_interface', { base_revision: 'x', device: 'radio0', ssid: 'Test', network: 'lan', encryption: 'psk2', key: 'short', hidden: false, disabled: false });
ok(badkey.value.code == 'invalid_key', '拒绝过短密码');
let badnet = invoke('create_interface', { base_revision: 'x', device: 'radio0', ssid: 'Test', network: 'wan', encryption: 'psk2', key: '12345678', hidden: false, disabled: false });
ok(badnet.value.code == 'network_not_eligible', '拒绝关联 WAN');
let badch = invoke('set_radio', { name: 'radio0', base_revision: 'x', channel: 200 });
ok(badch.value.code == 'invalid_channel', '拒绝非法信道');
let badchfor = invoke('set_radio', { name: 'radio0', base_revision: 'x', channel: 36 });
ok(badchfor.value.code == 'invalid_channel_for_radio', '拒绝不属于该 Radio 的信道');
let badmode = invoke('set_radio', { name: 'radio0', base_revision: 'x', htmode: 'HE80' });
ok(badmode.value.code == 'invalid_width_for_radio', '拒绝该模式不支持的通信宽度');
let badhtmode = invoke('set_radio', { name: 'radio0', base_revision: 'x', htmode: 'BOGUS' });
ok(badhtmode.value.code == 'invalid_htmode', '拒绝未知 htmode');
let badmodeid = invoke('set_radio', { name: 'radio0', base_revision: 'x', mode: 'g', width: 20 });
ok(badmodeid.value.code == 'invalid_mode', '拒绝未知无线模式');
let badwidth = invoke('set_radio', { name: 'radio0', base_revision: 'x', mode: 'n', width: 30 });
ok(badwidth.value.code == 'invalid_width', '拒绝非法通信宽度');
let legacybad = invoke('set_radio', { name: 'radio0', base_revision: 'x', mode: 'legacy', width: 40 });
ok(legacybad.value.code == 'invalid_mode_width', '拒绝 legacy 的非 20 MHz 宽度');
let widthfor = invoke('set_radio', { name: 'radio0', base_revision: 'x', mode: 'ax', width: 80 });
ok(widthfor.value.code == 'invalid_width_for_radio', '拒绝 Radio 不支持的模式宽度');
let bothmodes = invoke('set_radio', { name: 'radio0', base_revision: 'x', htmode: 'HE20', mode: 'ax', width: 20 });
ok(bothmodes.value.code == 'conflicting_radio_mode_args', '拒绝同时提交 htmode 与 mode/width');
let missingwidth = invoke('set_radio', { name: 'radio0', base_revision: 'x', mode: 'ax' });
ok(missingwidth.value.code == 'invalid_radio_mode_width', '要求 mode 与 width 成对提交');
let badchstr = invoke('set_radio', { name: 'radio0', base_revision: 'x', channel: 'bogus' });
ok(badchstr.value.code == 'invalid_channel', '拒绝非数字且非 auto 的信道');
let badtp = invoke('set_radio', { name: 'radio0', base_revision: 'x', txpower: 21 });
ok(badtp.value.code == 'invalid_txpower_for_radio', '拒绝驱动不支持的功率');
let badcountry = invoke('set_radio', { name: 'radio0', base_revision: 'x', country: 'ZZ' });
ok(badcountry.value.code == 'invalid_country_for_radio', '拒绝驱动不支持的国家码');
let oldDisabled = global.fixtures.wireless.radio0.disabled;
global.fixtures.wireless.radio0.disabled = '1';
let radiodisabled = invoke('create_interface', { base_revision: 'x', device: 'radio0', ssid: 'NoRadio', network: 'lan', encryption: 'psk2', key: '12345678', hidden: false, disabled: false });
ok(radiodisabled.value.code == 'radio_disabled', '禁止在禁用 Radio 上启用新接口');
global.fixtures.wireless.radio0.disabled = oldDisabled;

let oldWireless = global.fixtures.wireless;
global.fixtures.wireless = { radio0: oldWireless.radio0, default_radio0: oldWireless.default_radio0 };
let lastDelete = invoke('delete_interface', { section: 'default_radio0', base_revision: 'x' });
ok(lastDelete.value.code == 'last_interface', '拒绝删除最后一个 Wi-Fi Interface');
let manyInterfaces = { radio0: oldWireless.radio0 };
for (let i = 0; i < 32; i++)
	manyInterfaces['extra' + i] = { '.type': 'wifi-iface', '.name': 'extra' + i, 'device': 'radio0', 'mode': 'ap', 'ssid': 'x' + i, 'network': 'lan', 'encryption': 'none' };
global.fixtures.wireless = manyInterfaces;
let overLimit = invoke('create_interface', { base_revision: 'x', device: 'radio0', ssid: 'OverLimit', network: 'lan', encryption: 'none', key: '', hidden: false, disabled: false });
ok(overLimit.value.code == 'interface_limit', '拒绝超过每 Radio 16 个 Wi-Fi Interface 配置上限');
global.fixtures.wireless = oldWireless;


printf('\n[降级：ubus 不可用]\n');
global.fixtures.statys = global.fixtures.status;
delete global.fixtures.status;
let bad = invoke('status');
ok(bad.error == null, 'runtime 不可用时 status 仍返回结构化结果');
ok(bad.value.ok == false, 'status 明确标记失败而非伪造成功');
ok(length(bad.value.radios) == 0, 'status 失败时 radios 为空');

let probe_degraded = invoke('_probe');
ok(probe_degraded.error == null, 'runtime 不可用时 _probe 仍返回诊断');
ok(probe_degraded.value.wireless_status.code == -1, '_probe 记录 wireless status 不可用');
ok(probe_degraded.value.wireless_status.error != null, '_probe 给出 wireless status 错误信息');
ok(probe_degraded.value.iwinfo_devices.code == 0, '_probe 仍返回 iwinfo 查询结果');

let degraded = invoke('interfaces');
ok(degraded.error == null, 'runtime 不可用时 interfaces 仍可读配置');
ok(degraded.value.status_ok == false, 'interfaces 明确标记 runtime 不可用');
let dh = find(degraded.value.interfaces, x => x.section == 'default_radio0');
ok(dh.runtime == null, 'runtime 缺失时不伪造运行时数据');
ok(dh.ssid == 'Home-5G', '配置仍可读');

printf('\n结果：%d 通过，%d 失败\n', passes, fails);
exit(fails == 0 ? 0 : 1);
