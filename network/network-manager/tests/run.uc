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

printf('\n[DHCP options and reservations]\n');
ok(length(o.reservations) == 1 && o.reservations[0].section == 'reserved_printer' && o.reservations[0].macs[0] == 'aa:bb:cc:dd:ee:ff', 'overview 返回地址预留');
ok(length(o.leases) == 0, 'overview 租约列表在无租约文件时为空');
let lanDhcp = o.lan.dhcp;
ok(lanDhcp.enabled == true && length(lanDhcp.dns) == 0, 'overview 返回 DHCPv4 开关和空 DNS');
let d = update({ dhcp_enabled: 'x' });
ok(d.code == 'invalid_dhcp_enabled', '拒绝非法 DHCP 开关');
d = update({ dns: 'not-an-ip', dns_changed: true });
ok(d.code == 'invalid_dns', '拒绝非法 DHCP 下发 DNS');
d = update({ dhcp_enabled: '0' });
ok(d.ok == false && d.code == 'apply_failed', '离线桩中关闭 DHCP 进入写路径后安全失败');
let saveRes = invoke('save_reservation', { section: '', base_revision: o.revision, name: 'laptop', mac: '02:22:33:44:55:66', ip: '192.168.105.51' }).value;
ok(saveRes.ok == false && saveRes.code == 'apply_failed', '离线桩中有效地址预留进入写路径后安全失败');
saveRes = invoke('save_reservation', { section: '', base_revision: o.revision, name: 'laptop', mac: 'aa:bb:cc:dd:ee:ff', ip: '192.168.105.51' }).value;
ok(saveRes.code == 'duplicate_reservation', '拒绝重复 MAC 预留');
saveRes = invoke('save_reservation', { section: '', base_revision: o.revision, name: 'laptop', mac: '02:22:33:44:55:66', ip: '192.168.105.50' }).value;
ok(saveRes.code == 'duplicate_reserved_ip', '拒绝重复 IP 预留');
saveRes = invoke('save_reservation', { section: '', base_revision: o.revision, name: 'bad name', mac: '02:22:33:44:55:66', ip: '192.168.105.52' }).value;
ok(saveRes.code == 'invalid_reservation_name', '拒绝含空格预留名称');
saveRes = invoke('save_reservation', { section: '', base_revision: o.revision, name: 'bad', mac: '01:00:5e:00:00:01', ip: '192.168.105.52' }).value;
ok(saveRes.code == 'invalid_mac', '拒绝组播 MAC 预留');
saveRes = invoke('save_reservation', { section: '', base_revision: o.revision, name: 'bad', mac: '02:22:33:44:55:66', ip: '192.168.106.52' }).value;
ok(saveRes.code == 'invalid_reserved_ip', '拒绝子网外预留 IP');
saveRes = invoke('save_reservation', { section: '', base_revision: o.revision, name: 'bad', mac: '02:22:33:44:55:66', ip: '192.168.105.1' }).value;
ok(saveRes.code == 'invalid_reserved_ip', '拒绝把路由器地址作为预留 IP');
saveRes = invoke('save_reservation', { section: 'reserved_printer', base_revision: o.revision, name: 'printer', mac: 'aa:bb:cc:dd:ee:ff', ip: '192.168.105.50' }).value;
ok(saveRes.code == 'no_change', '已有预留原样提交检测无变化');
saveRes = invoke('save_reservation', { section: '', base_revision: o.revision, name: 'laptop', mac: '02:22:33:44:55:66', ip: '192.168.105.51' }).value;
let delRes = invoke('delete_reservation', { section: 'missing', base_revision: o.revision }).value;
ok(delRes.code == 'reservation_not_found', '拒绝删除不存在的预留');
delRes = invoke('delete_reservation', { section: 'reserved_printer', base_revision: o.revision }).value;
ok(delRes.ok == false && delRes.code == 'apply_failed', '离线桩中删除预留进入写路径后安全失败');

printf('\n[bridges and local networks]\n');
ok(length(o.bridges) == 2 && find(o.bridges, b => b.name == 'br-lan') != null, 'overview 返回网桥');
let brlan = find(o.bridges, b => b.name == 'br-lan');
ok(brlan.ports[0] == 'lan2' && brlan.used_by[0] == 'lan', '网桥返回端口和所属接口');
ok(length(o.zones) == 2 && find(o.zones, z => z.name == 'lan') != null, 'overview 返回防火墙区域');
let bv = invoke('save_bridge', { section: '', base_revision: o.revision, name: 'br-lan', ports: 'lan7', stp: '0' }).value;
ok(bv.code == 'bridge_name_exists', '拒绝重复网桥名');
bv = invoke('save_bridge', { section: '', base_revision: o.revision, name: 'br-new', ports: 'lan1', stp: '0' }).value;
ok(bv.code == 'port_in_use', '拒绝使用已被 WAN2 占用的端口');
bv = invoke('save_bridge', { section: '', base_revision: o.revision, name: 'br-new', ports: 'eth0', stp: '0' }).value;
ok(bv.code == 'invalid_bridge_port', '拒绝内部 eth0 作为网桥端口');
bv = invoke('save_bridge', { section: '', base_revision: o.revision, name: 'br-new', ports: 'lan7', stp: '0' }).value;
ok(bv.ok == false && bv.code == 'apply_failed', '离线桩中有效新建网桥进入写路径后安全失败');
bv = invoke('delete_bridge', { section: 'brlansec', base_revision: o.revision }).value;
ok(bv.code == 'bridge_in_use', '拒绝删除仍在使用的网桥');
let ln = invoke('save_local_network', { section: '', base_revision: o.revision, name: 'lan', device: 'br-extra', ipaddr: '192.168.200.1/24', dhcp_start: '192.168.200.100', dhcp_end: '192.168.200.199', leasetime: '12h', dhcp_enabled: '1', dns_changed: false, dns: '', zone: 'lan' }).value;
ok(ln.code == 'interface_name_exists', '拒绝重复的本地网络接口名');
ln = invoke('save_local_network', { section: '', base_revision: o.revision, name: 'testnet', device: 'missing', ipaddr: '192.168.200.1/24', dhcp_start: '192.168.200.100', dhcp_end: '192.168.200.199', leasetime: '12h', dhcp_enabled: '1', dns_changed: false, dns: '', zone: 'lan' }).value;
ok(ln.code == 'invalid_device', '拒绝不存在的网桥设备');
ln = invoke('save_local_network', { section: '', base_revision: o.revision, name: 'testnet', device: 'br-extra', ipaddr: '192.168.105.1/24', dhcp_start: '192.168.105.100', dhcp_end: '192.168.105.199', leasetime: '12h', dhcp_enabled: '1', dns_changed: false, dns: '', zone: 'lan' }).value;
ok(ln.ok == false && ln.code == 'subnet_conflict', '本地网络拒绝与主网络重叠的网段');
ln = invoke('save_local_network', { section: '', base_revision: o.revision, name: 'testnet', device: 'br-extra', ipaddr: '192.168.200.1/24', dhcp_start: '192.168.201.100', dhcp_end: '192.168.201.199', leasetime: '12h', dhcp_enabled: '1', dns_changed: false, dns: '', zone: 'lan' }).value;
ok(ln.code == 'invalid_dhcp_range', '本地网络拒绝子网外 DHCP 地址池');
ln = invoke('save_local_network', { section: '', base_revision: o.revision, name: 'testnet', device: 'br-extra', ipaddr: '192.168.200.1/24', dhcp_start: '192.168.200.100', dhcp_end: '192.168.200.199', leasetime: '12h', dhcp_enabled: '1', dns_changed: false, dns: '', zone: 'nowhere' }).value;
ok(ln.code == 'invalid_zone', '本地网络拒绝不存在的防火墙区域');
ln = invoke('save_local_network', { section: '', base_revision: o.revision, name: 'testnet', device: 'br-extra', ipaddr: '192.168.200.1/24', dhcp_start: '192.168.200.100', dhcp_end: '192.168.200.199', leasetime: '12h', dhcp_enabled: '1', dns_changed: false, dns: '', zone: 'lan' }).value;
ok(ln.ok == false && ln.code == 'apply_failed', '离线桩中有效新增本地网络进入写路径后安全失败');
ln = invoke('delete_local_network', { section: 'lan', base_revision: o.revision }).value;
ok(ln.code == 'interface_not_editable', '拒绝删除主网络接口');
ln = invoke('delete_local_network', { section: 'missing', base_revision: o.revision }).value;
ok(ln.code == 'interface_not_found', '拒绝删除不存在的网络接口');

printf('\n[IPv6]\n');
ok(o.lan.ipv6 && o.lan.ipv6.enabled == true && o.lan.ipv6.prefix_len == 60 && o.lan.ipv6.ra == true && o.lan.ipv6.dhcpv6 == false, 'overview 返回 LAN IPv6 配置默认值');
let v6 = invoke('update_lan_ipv6', { base_revision: 'bad', enabled: '1', prefix_len: '60', ra: '1', dhcpv6: '0' }).value;
ok(v6.code == 'conflict', 'IPv6 拒绝过期 revision');
v6 = invoke('update_lan_ipv6', { base_revision: o.revision, enabled: 'x', prefix_len: '60', ra: '1', dhcpv6: '0' }).value;
ok(v6.code == 'invalid_ipv6_enabled', '拒绝非法 IPv6 开关');
v6 = invoke('update_lan_ipv6', { base_revision: o.revision, enabled: '1', prefix_len: '0', ra: '1', dhcpv6: '0' }).value;
ok(v6.code == 'invalid_ipv6_prefix', '拒绝非法 IPv6 前缀长度');
v6 = invoke('update_lan_ipv6', { base_revision: o.revision, enabled: '1', prefix_len: '60', ra: '1', dhcpv6: '0' }).value;
ok(v6.code == 'no_change', '相同 IPv6 配置检测无变化');
v6 = invoke('update_lan_ipv6', { base_revision: o.revision, enabled: '1', prefix_len: '64', ra: '1', dhcpv6: '1' }).value;
ok(v6.ok == false && v6.code == 'apply_failed', '离线桩中有效 IPv6 修改进入写路径后安全失败');
v6 = invoke('update_lan_ipv6', { base_revision: o.revision, enabled: '0', prefix_len: '60', ra: '1', dhcpv6: '1' }).value;
ok(v6.ok == false && v6.code == 'apply_failed', '离线桩中关闭 IPv6 进入写路径后安全失败');

printf('\n[firewall zones, forwards and DMZ]\n');
ok(o.firewall && length(o.firewall.zones) == 2 && length(o.firewall.redirects) == 0 && o.firewall.dmz.enabled == false, 'overview 返回 firewall 数据');
ok(find(o.zones, z => z.name == 'lan').allow_wan == true, 'lan zone 识别现有 lan→wan forwarding');
let zr = invoke('save_firewall_zone', { section: '', base_revision: o.revision, name: 'lan', networks: '', input: 'ACCEPT', output: 'ACCEPT', forward: 'REJECT', masq: '', mtu_fix: '', allow_wan: '0' }).value;
ok(zr.code == 'zone_name_exists', '拒绝重复 firewall zone 名');
zr = invoke('save_firewall_zone', { section: '', base_revision: o.revision, name: 'z new!', networks: '', input: 'ACCEPT', output: 'ACCEPT', forward: 'REJECT', masq: '', mtu_fix: '', allow_wan: '0' }).value;
ok(zr.code == 'invalid_zone_name', '拒绝非法 zone 名称');
zr = invoke('save_firewall_zone', { section: '', base_revision: o.revision, name: 'extra', networks: '', input: 'ALLOW', output: 'ACCEPT', forward: 'REJECT', masq: '', mtu_fix: '', allow_wan: '0' }).value;
ok(zr.code == 'invalid_zone_policy', '拒绝非法 zone 策略');
zr = invoke('save_firewall_zone', { section: '', base_revision: o.revision, name: 'extra', networks: 'lan', input: 'ACCEPT', output: 'ACCEPT', forward: 'REJECT', masq: '', mtu_fix: '', allow_wan: '0' }).value;
ok(zr.code == 'network_in_other_zone', '拒绝把已有 zone 的接口分配给新 zone');
zr = invoke('save_firewall_zone', { section: 'zlan', base_revision: o.revision, name: 'lan', networks: 'lan', input: 'ACCEPT', output: 'ACCEPT', forward: 'ACCEPT', masq: '', mtu_fix: '', allow_wan: '1' }).value;
ok(zr.code == 'no_change', '已有 zone 相同配置检测无变化');
zr = invoke('save_firewall_zone', { section: '', base_revision: o.revision, name: 'extra', networks: '', input: 'REJECT', output: 'ACCEPT', forward: 'REJECT', masq: '', mtu_fix: '', allow_wan: '0' }).value;
ok(zr.ok == false && zr.code == 'apply_failed', '离线桩中有效新建 zone 进入写路径后安全失败');
zr = invoke('delete_firewall_zone', { section: 'zlan', base_revision: o.revision }).value;
ok(zr.code == 'zone_builtin', '拒绝删除内置 lan zone');
zr = invoke('delete_firewall_zone', { section: 'missing', base_revision: o.revision }).value;
ok(zr.code == 'zone_not_found', '拒绝删除不存在的 zone');
let rd = invoke('save_redirect', { section: '', base_revision: o.revision, name: 'Web', proto: 'tcp', ext_port: '8080', dest_ip: '192.168.105.1', dest_port: '80', enabled: '1' }).value;
ok(rd.code == 'invalid_dest_ip', '端口转发拒绝把路由器地址作为内部 IP');
rd = invoke('save_redirect', { section: '', base_revision: o.revision, name: 'Web', proto: 'tcp', ext_port: '8080', dest_ip: '192.168.106.20', dest_port: '80', enabled: '1' }).value;
ok(rd.code == 'invalid_dest_ip', '端口转发拒绝 LAN 子网外内部 IP');
rd = invoke('save_redirect', { section: '', base_revision: o.revision, name: 'Web', proto: 'tcp', ext_port: '8080', dest_ip: '192.168.105.20', dest_port: '80', enabled: '1' }).value;
ok(rd.ok == false && rd.code == 'apply_failed', '离线桩中有效端口转发进入写路径后安全失败');
rd = invoke('save_redirect', { section: '', base_revision: o.revision, name: 'Web', proto: 'tcp', ext_port: '0', dest_ip: '192.168.105.20', dest_port: '80', enabled: '1' }).value;
ok(rd.code == 'invalid_external_port', '拒绝非法外部端口');
rd = invoke('save_redirect', { section: '', base_revision: o.revision, name: 'Web', proto: 'tcp', ext_port: '8080', dest_ip: '192.168.105.20', dest_port: '70000', enabled: '1' }).value;
ok(rd.code == 'invalid_dest_port', '拒绝非法内部端口');
rd = invoke('save_redirect', { section: '', base_revision: o.revision, name: 'Web', proto: 'gre', ext_port: '8080', dest_ip: '192.168.105.20', dest_port: '80', enabled: '1' }).value;
ok(rd.code == 'invalid_redirect_proto', '拒绝非法转发协议');
rd = invoke('delete_redirect', { section: 'missing', base_revision: o.revision }).value;
ok(rd.code == 'redirect_not_found', '拒绝删除不存在的端口转发');
let dm = invoke('save_dmz', { base_revision: o.revision, enabled: '1', dest_ip: '192.168.105.20' }).value;
ok(dm.ok == false && dm.code == 'apply_failed', '离线桩中有效 DMZ 进入写路径后安全失败');
dm = invoke('save_dmz', { base_revision: o.revision, enabled: '1', dest_ip: '192.168.106.20' }).value;
ok(dm.code == 'invalid_dmz_ip', 'DMZ 拒绝 LAN 子网外地址');
dm = invoke('save_dmz', { base_revision: o.revision, enabled: '0', dest_ip: '' }).value;
ok(dm.code == 'no_change', '关闭不存在的 DMZ 检测无变化');

printf('\n[WAN route priority]\n');
ok(find(o.wan, w => w.name == 'wan') != null && find(o.wan, w => w.name == 'wan').metric == null, 'overview 返回 WAN metric 默认空');
let wm = invoke('save_wan_metric', { name: 'missing', base_revision: o.revision, metric: '20' }).value;
ok(wm.code == 'wan_not_found', '拒绝不存在 WAN 的优先级修改');
wm = invoke('save_wan_metric', { name: 'lan', base_revision: o.revision, metric: '20' }).value;
ok(wm.code == 'wan_not_editable', '拒绝把非 WAN zone 接口设置路由优先级');
wm = invoke('save_wan_metric', { name: 'wan', base_revision: o.revision, metric: 'abc' }).value;
ok(wm.code == 'invalid_metric', '拒绝非法 metric 字符串');
wm = invoke('save_wan_metric', { name: 'wan', base_revision: o.revision, metric: '0' }).value;
ok(wm.code == 'invalid_metric', '拒绝 metric 0');
wm = invoke('save_wan_metric', { name: 'wan', base_revision: o.revision, metric: '70000' }).value;
ok(wm.code == 'invalid_metric', '拒绝超出范围 metric');
wm = invoke('save_wan_metric', { name: 'wan', base_revision: o.revision, metric: '' }).value;
ok(wm.code == 'no_change', '默认 metric 空值检测无变化');
wm = invoke('save_wan_metric', { name: 'wan', base_revision: o.revision, metric: '20' }).value;
ok(wm.ok == false && wm.code == 'apply_failed', '离线桩中有效 metric 修改进入写路径后安全失败');

printf('\n[DNS upstream and DoH]\n');
ok(o.dns && o.dns.mode == 'auto' && length(o.dns.servers) == 0 && o.dns.doh_available == false, 'overview 返回 DNS 自动模式与 DoH 不可用');
let dn = invoke('save_dns', { base_revision: o.revision, mode: 'weird' }).value;
ok(dn.code == 'invalid_dns_mode', '拒绝非法 DNS 模式');
dn = invoke('save_dns', { base_revision: o.revision, mode: 'custom', servers: 'bad-dns' }).value;
ok(dn.code == 'invalid_dns_servers', '拒绝非法自定义上游 DNS');
dn = invoke('save_dns', { base_revision: o.revision, mode: 'custom', servers: '' }).value;
ok(dn.code == 'invalid_dns_servers', '要求自定义模式至少一个 DNS');
dn = invoke('save_dns', { base_revision: o.revision, mode: 'auto' }).value;
ok(dn.code == 'no_change', '自动 DNS 模式检测无变化');
dn = invoke('save_dns', { base_revision: o.revision, mode: 'custom', servers: '1.1.1.1,8.8.8.8' }).value;
ok(dn.ok == false && dn.code == 'apply_failed', '离线桩中有效自定义 DNS 进入写路径后安全失败');
dn = invoke('save_dns', { base_revision: o.revision, mode: 'doh', doh_url: 'https://cloudflare-dns.com/dns-query', doh_bootstrap: '1.1.1.1' }).value;
ok(dn.code == 'doh_unavailable', '未安装 DoH 组件时拒绝 DoH');

printf('\n[port roles]\n');
ok(find(o.ports, p => p.name == 'lan2').role == 'lan' && find(o.ports, p => p.name == 'lan1').role == 'wan', 'overview 返回端口角色');
let pr = invoke('save_port_role', { port: 'lan2', base_revision: o.revision, role: 'lan' }).value;
ok(pr.code == 'no_change', 'LAN 端口角色相同检测无变化');
pr = invoke('save_port_role', { port: 'lan1', base_revision: o.revision, role: 'wan' }).value;
ok(pr.code == 'no_change', 'WAN 端口角色相同检测无变化');
pr = invoke('save_port_role', { port: 'lan2', base_revision: o.revision, role: 'weird' }).value;
ok(pr.code == 'invalid_port_role', '拒绝非法端口角色');
pr = invoke('save_port_role', { port: 'lan1', base_revision: o.revision, role: 'lan' }).value;
ok(pr.code == 'port_used_by_interface', '拒绝切换被非自动接口占用的端口');
pr = invoke('save_port_role', { port: 'lan2', base_revision: o.revision, role: 'wan' }).value;
ok(pr.ok == false && pr.code == 'apply_failed', '离线桩中把 LAN 端口切换为 WAN 进入写路径后安全失败');
pr = invoke('save_port_role', { port: 'lan2', base_revision: o.revision, role: 'unassigned' }).value;
ok(pr.ok == false && pr.code == 'apply_failed', '离线桩中把 LAN 端口释放为未分配进入写路径后安全失败');
pr = invoke('save_port_role', { port: 'missingport', base_revision: o.revision, role: 'wan' }).value;
ok(pr.code == 'port_not_found', '拒绝不存在的端口');

printf('\n[VLAN sub-interfaces]\n');
let vl = invoke('save_vlan', { section: '', base_revision: o.revision, name: 'vlan7', ifname: 'lan2', vid: '20' }).value;
ok(vl.code == 'port_in_bridge', 'VLAN 拒绝底层端口仍在网桥中');
vl = invoke('save_vlan', { section: '', base_revision: o.revision, name: 'vlan7', ifname: 'lan7', vid: '0' }).value;
ok(vl.code == 'invalid_vid', 'VLAN 拒绝非法 VID 0');
vl = invoke('save_vlan', { section: '', base_revision: o.revision, name: 'vlan7', ifname: 'lan7', vid: '4095' }).value;
ok(vl.code == 'invalid_vid', 'VLAN 拒绝 VID 4095');
vl = invoke('save_vlan', { section: '', base_revision: o.revision, name: 'lan', ifname: 'lan7', vid: '20' }).value;
ok(vl.code == 'vlan_name_exists', 'VLAN 拒绝与接口名冲突的设备名');
vl = invoke('save_vlan', { section: '', base_revision: o.revision, name: 'vlan7', ifname: 'missingport', vid: '20' }).value;
ok(vl.code == 'invalid_vlan_port', 'VLAN 拒绝不存在的物理端口');
vl = invoke('save_vlan', { section: '', base_revision: o.revision, name: 'vlan7', ifname: 'lan7', vid: '20' }).value;
ok(vl.ok == false && vl.code == 'apply_failed', '离线桩中有效 VLAN 创建进入写路径后安全失败');
vl = invoke('delete_vlan', { section: 'missing', base_revision: o.revision }).value;
ok(vl.code == 'vlan_not_found', '拒绝删除不存在的 VLAN');

printf('\n结果：%d 通过，%d 失败\n', passes, fails);
exit(fails == 0 ? 0 : 1);
