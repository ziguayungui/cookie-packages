#!/usr/bin/ucode
// SPDX-License-Identifier: MIT
// Offline tests for the standalone network.manager backend.
'use strict';

let fails = 0;
let passes = 0;

function ok(cond, name) {
	if (cond) { passes++; printf('  PASS  %s\n', name); }
	else { fails++; printf('  FAIL  %s\n', name); }
}

function find(list, pred) {
	for (let v in list)
		if (pred(v)) return v;
	return null;
}

let plugin = require('network_manager');
let api = plugin['network.manager'];

function invoke(method, args) {
	let captured = { value: null, error: null };
	let req = {
		args: args ?? {},
		info: { acl: {}, object: { name: 'network.manager' }, method: method },
		defer: function() { return {}; },
		reply: function(o) { captured.value = o; },
		error: function(code, msg) { captured.error = { code: code, msg: msg }; }
	};
	api[method].call(req);
	return captured;
}

printf('\n[overview]\n');
let ov = invoke('overview');
let o = ov.value;
ok(o && o.ok == true, 'overview 成功');
ok(o.runtime_ok == true, 'runtime_ok 为 true');
ok(o.revision != null && length(o.revision) > 0, '返回配置 revision');
ok(o.lan.name == 'lan' && o.lan.ipaddr == '192.168.105.1/24', '主网络地址正确');
ok(o.lan.editable == true, '主网络可编辑');
ok(o.lan.dhcp.start_addr == '192.168.105.100' && o.lan.dhcp.end_addr == '192.168.105.249', '缺省 DHCP 范围按 /24 计算');
ok(o.lan.dhcp.leasetime == '12h' && o.lan.dhcp.limit == 150, '缺省租期和地址数正确');
ok(length(o.lan.ssids) == 2 && o.lan.ssids[0].section == 'default_radio0', '返回绑定到主网络的 SSID');
ok(o.lan.runtime_ipv4[0] == '192.168.105.1/24', '返回运行时地址');
ok(length(o.networks) == 1, '本地网络只包含 lan');
ok(length(o.wan) == 3, '识别三条 WAN/wan6 接口');
let wan2 = find(o.wan, w => w.name == 'wan2');
ok(wan2 && wan2.up == true && wan2.gateway == '192.168.99.1' && wan2.zone == 'wan', 'wan2 状态、网关、zone 正确');
let wan = find(o.wan, w => w.name == 'wan');
ok(wan && wan.editable == true && wan.proto == 'dhcp' && wan.has_password == false, 'WAN wan 可编辑且不含密码');
let wan6 = find(o.wan, w => w.name == 'wan6');
ok(wan6 && wan6.editable == false, 'wan6 是 IPv6-only，不可在本轮编辑');
let lan1 = find(o.ports, p => p.name == 'lan1');
ok(lan1 && lan1.owner == 'wan2' && lan1.carrier == true, 'lan1 端口归属 wan2');
let lan2 = find(o.ports, p => p.name == 'lan2');
ok(lan2 && lan2.owner == 'lan' && lan2.bridge == 'br-lan', 'lan2 端口归属 lan/br-lan');
let pon = find(o.ports, p => p.name == 'pon0');
ok(pon && pon.owner == 'wan' && pon.carrier == false, 'pon0 端口归属 wan 且未连接');
let eth0 = find(o.ports, p => p.name == 'eth0');
ok(eth0 && eth0.internal == true, 'eth0 标记为内部设备');
ok(find(o.ports, p => p.name == 'phy0-ap0') == null, '端口列表不包含 Wi-Fi 接口');

printf('\n[status]\n');
let st = invoke('status').value;
ok(st.ok == true && st.task == null, 'status 返回 revision 且无待确认任务');
ok(st.revision == o.revision, 'status 与 overview 的 revision 一致');

printf('\n[runtime unavailable]\n');
let savedDump = global.nmDumpOverride;
global.nmDumpOverride = '';
let o2 = invoke('overview').value;
ok(o2.ok == true && o2.runtime_ok == false, 'netifd dump 不可用仍返回配置');
ok(o2.lan.ipaddr == '192.168.105.1/24', '运行时失败不伪造配置丢失');
global.nmDumpOverride = savedDump;

function update(changes) {
	let a = {
		base_revision: o.revision,
		ipaddr: '192.168.105.1/24',
		dhcp_start: '192.168.105.100',
		dhcp_end: '192.168.105.249',
		leasetime: '12h'
	};
	for (let k in (changes ?? {}))
		a[k] = changes[k];
	return invoke('update_lan', a).value;
}

printf('\n[validation]\n');
let r = update({ base_revision: 'bad' });
ok(r.code == 'conflict', '拒绝过期的 base_revision');

r = update({ ipaddr: '192.168.105.1' });
ok(r.code == 'invalid_ipaddr', '拒绝缺少前缀的 LAN 地址');

r = update({ ipaddr: '192.168.105.1/4', dhcp_start: '192.168.105.100', dhcp_end: '192.168.105.249' });
ok(r.code == 'invalid_prefix', '拒绝非法前缀');

r = update({ ipaddr: '8.8.8.1/24', dhcp_start: '8.8.8.100', dhcp_end: '8.8.8.200' });
ok(r.code == 'invalid_subnet', '拒绝公网 LAN 子网');

r = update({ ipaddr: '192.168.105.150/24' });
ok(r.code == 'dhcp_range_conflict', '拒绝包含路由器地址的 DHCP 地址池');

r = update({ dhcp_start: '192.168.106.100', dhcp_end: '192.168.106.200' });
ok(r.code == 'invalid_dhcp_range', '拒绝超出 LAN 子网的 DHCP 地址池');

r = update({ dhcp_start: '192.168.105.200', dhcp_end: '192.168.105.100' });
ok(r.code == 'invalid_dhcp_range', '拒绝起始地址大于结束地址');

r = update({ leasetime: 'banana' });
ok(r.code == 'invalid_leasetime', '拒绝非法 DHCP 租期');

r = update({ ipaddr: '192.168.99.1/24', dhcp_start: '192.168.99.100', dhcp_end: '192.168.99.200' });
ok(r.ok == false && r.code == 'subnet_conflict' && r.conflict == 'wan2', '拒绝与 WAN 运行地址重叠的 LAN 子网');

r = update({ ipaddr: '192.168.105.2/24', dhcp_start: '192.168.105.100', dhcp_end: '192.168.105.249' });
ok(r.ok == false && r.code == 'apply_failed', '离线桩中有效变更进入写路径后安全失败（不崩溃）');

printf('\n[WAN validation]\n');
function updateWan(changes) {
	let a = {
		name: 'wan', base_revision: o.revision, proto: 'dhcp', ipaddr: '', gateway: '',
		dns: '', username: '', password: ''
	};
	for (let k in (changes ?? {})) a[k] = changes[k];
	return invoke('update_wan', a).value;
}
let w = updateWan({ name: 'nope', proto: 'dhcp' });
ok(w.code == 'wan_not_found', '拒绝不存在的 WAN 接口');
w = updateWan({ name: 'wan6', proto: 'dhcp' });
ok(w.code == 'wan_not_editable', '拒绝编辑 IPv6-only wan6');
w = updateWan({ proto: 'pptp' });
ok(w.code == 'invalid_wan_proto', '拒绝不支持的 WAN 协议');
w = updateWan({ proto: 'dhcp' });
ok(w.code == 'no_change', 'DHCP → DHCP 检测无变化');
w = updateWan({ proto: 'static', ipaddr: '203.0.113.2', gateway: '203.0.113.1' });
ok(w.code == 'invalid_wan_ipaddr', '静态 WAN 拒绝缺少前缀的 CIDR');
w = updateWan({ proto: 'static', ipaddr: '203.0.113.2/31', gateway: '203.0.113.1' });
ok(w.code == 'invalid_prefix', '静态 WAN 拒绝 /31');
w = updateWan({ proto: 'static', ipaddr: '127.0.0.2/24', gateway: '127.0.0.1' });
ok(w.code == 'invalid_wan_ipaddr', '静态 WAN 拒绝回环地址');
w = updateWan({ proto: 'static', ipaddr: '203.0.113.2/24', gateway: '203.0.114.1' });
ok(w.code == 'invalid_gateway', '静态 WAN 拒绝不在子网的网关');
w = updateWan({ proto: 'static', ipaddr: '203.0.113.2/24', gateway: '203.0.113.2' });
ok(w.code == 'invalid_gateway', '静态 WAN 拒绝网关等于自身地址');
w = updateWan({ proto: 'static', ipaddr: '203.0.113.2/24', gateway: '203.0.113.1', dns: '1.1.1.1, nope' });
ok(w.code == 'invalid_dns', '静态 WAN 拒绝非法 DNS');
w = updateWan({ proto: 'static', ipaddr: '192.168.105.2/24', gateway: '192.168.105.1' });
ok(w.ok == false && w.code == 'subnet_conflict' && w.conflict == 'lan', '静态 WAN 拒绝与 LAN 子网重叠');
w = updateWan({ proto: 'pppoe', username: 'user@isp', password: '' });
ok(w.code == 'password_required', '首次 PPPoE 必须提供密码');
w = updateWan({ proto: 'pppoe', username: '   ', password: 'secret' });
ok(w.code == 'invalid_pppoe_username', 'PPPoE 拒绝空用户名');
w = updateWan({ proto: 'static', ipaddr: '203.0.113.2/24', gateway: '203.0.113.1', dns: '1.1.1.1,8.8.8.8' });
ok(w.ok == false && w.code == 'apply_failed', '离线桩中有效静态 WAN 变更进入写路径后安全失败');
w = updateWan({ proto: 'pppoe', username: 'user@isp', password: 'secret' });
ok(w.ok == false && w.code == 'apply_failed', '离线桩中有效 PPPoE 变更进入写路径后安全失败');

printf('\n结果：%d 通过，%d 失败\n', passes, fails);
exit(fails == 0 ? 0 : 1);
