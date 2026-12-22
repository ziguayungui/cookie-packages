#!/usr/bin/ucode
// SPDX-License-Identifier: MIT
//
// network.manager — standalone network management backend (rpcd/ubus)
//
// First vertical slice (independent from wifi.manager):
//   * read-only network overview: local network, WAN interfaces, ports
//   * edit the main LAN interface IPv4 address and its DHCP pool/lease
//   * durable commit-confirm transaction spanning /etc/config/network and dhcp
//
// Configuration is read through UCI. Runtime facts come from netifd's ubus
// objects. No network/wireless secrets are returned by this API.

'use strict';

const fs = require('fs');
const uci = require('uci');
const digest = require('digest');

const NETWORK_FILE = '/etc/config/network';
const DHCP_FILE = '/etc/config/dhcp';
const FIREWALL_FILE = '/etc/config/firewall';
const DOH_FILE = '/etc/config/https-dns-proxy';
const WIRELESS_FILE = '/etc/config/wireless';

const STATE_DIR = '/etc/network-manager';
const PENDING_DIR = STATE_DIR + '/pending';
const TXN_HELPER = '/usr/libexec/network-manager-pending';
const TXN_WAIT = '/usr/libexec/network-manager-wait';
const LAN = 'lan';
const DEFAULT_TIMEOUT = 120;
const MIN_TIMEOUT = 15;
const MAX_TIMEOUT = 300;

function fail(code, error, extra) {
	let r = { ok: false, code: code, error: error };

	if (extra != null)
		for (let k in extra)
			r[k] = extra[k];

	return r;
}

function read_text(path) {
	try {
		let s = fs.readfile(path);
		return type(s) == 'string' ? s : null;
	}
	catch (e) {
		return null;
	}
}

function exists(path) {
	try {
		return fs.stat(path) != null;
	}
	catch (e) {
		return false;
	}
}

function run_cmd(cmd) {
	let p = null;
	let out = '';

	try {
		p = fs.popen(cmd, 'r');
		if (p) {
			let s = p.read('all');
			out = type(s) == 'string' ? s : '';
			p.close();
		}
	}
	catch (e) {
	}

	return out;
}

function ubus_json(cmd) {
	let raw = run_cmd('/bin/ubus call ' + cmd + ' 2>/dev/null');
	if (raw == '')
		return null;

	try {
		let data = json(raw);
		return type(data) == 'object' ? data : null;
	}
	catch (e) {
		return null;
	}
}

function shell_quote(value) {
	if (value == null)
		return "''";
	return "'" + replace(`${value}`, "'", "'\\''") + "'";
}

/* UCI string-or-list options are normalized to arrays. */
function as_array(value) {
	if (value == null)
		return [];

	if (type(value) == 'array')
		return value;

	return [ value ];
}

function read_config(name) {
	let cursor = uci.cursor();
	let cfg = {};

	try {
		if (!cursor.load(name))
			return {};

		cfg = cursor.get_all(name) ?? {};
	}
	catch (e) {
		return {};
	}

	let out = {};

	for (let key in cfg) {
		let sec = cfg[key];

		if (type(sec) == 'object' && sec['.type']) {
			let copy = {};

			for (let field in sec)
				copy[field] = sec[field];

			out[key] = copy;
		}
	}

	return out;
}

function interface_sections(cfg) {
	let out = {};

	for (let k in cfg)
		if (cfg[k]['.type'] == 'interface')
			out[k] = cfg[k];

	return out;
}

function zone_of_network(fw) {
	let map = {};

	for (let k in fw) {
		let sec = fw[k];

		if (sec['.type'] != 'zone' || type(sec.name) != 'string')
			continue;

		for (let n in as_array(sec.network))
			if (type(n) == 'string')
				map[n] = sec.name;
	}

	return map;
}

function config_revision() {
	let network = read_text(NETWORK_FILE) ?? '';
	let dhcp = read_text(DHCP_FILE) ?? '';
	let firewall = read_text(FIREWALL_FILE) ?? '';

	return digest.sha256(network + '\n--dhcp--\n' + dhcp + '\n--firewall--\n' + firewall);
}

// ---- IPv4 helpers -------------------------------------------------------

function ipv4_to_int(s) {
	if (type(s) != 'string')
		return null;

	let m = match(s, /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);

	if (m == null)
		return null;

	let parts = [];

	for (let i = 1; i <= 4; i++) {
		let n = int(m[i]);

		if (n < 0 || n > 255)
			return null;

		push(parts, n);
	}

	return parts[0] * 16777216 + parts[1] * 65536 + parts[2] * 256 + parts[3];
}

function int_to_ipv4(n) {
	let x = int(n) & 0xFFFFFFFF;

	return sprintf('%d.%d.%d.%d',
		(x >> 24) & 0xFF, (x >> 16) & 0xFF, (x >> 8) & 0xFF, x & 0xFF);
}

function parse_cidr(s) {
	if (type(s) != 'string')
		return null;

	let m = match(s, /^([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})\/([0-9]{1,2})$/);

	if (m == null)
		return null;

	let ip = ipv4_to_int(m[1]);
	let prefix = int(m[2]);

	if (ip == null || prefix < 0 || prefix > 32)
		return null;

	let mask = prefix == 0 ? 0 : ((0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF);
	let network = ip & mask;
	let broadcast = (network | (~mask & 0xFFFFFFFF)) & 0xFFFFFFFF;

	return {
		address: ip,
		prefix: prefix,
		mask: mask,
		network: network,
		broadcast: broadcast,
		cidr: `${int_to_ipv4(ip)}/${prefix}`
	};
}

function cidr_of_lan(lan, netmask) {
	let raw = as_array(lan.ipaddr)[0] ?? null;

	if (raw == null)
		return null;

	if (index(raw, '/') >= 0)
		return parse_cidr(raw);

	if (netmask != null) {
		let mask = ipv4_to_int(netmask);

		if (mask == null)
			return null;

		let prefix = 0;

		for (let i = 0; i < 32; i++)
			if ((mask >> (31 - i)) & 1)
				prefix++;

		return parse_cidr(`${raw}/${prefix}`);
	}

	return parse_cidr(`${raw}/24`);
}

function is_rfc1918_subnet(sub) {
	/* Require the whole subnet to fit in a private range. */
	if (sub.prefix >= 8 && (sub.network & 0xFF000000) == 0x0A000000)
		return true;

	if (sub.prefix >= 12 && (sub.network & 0xFFF00000) == 0xAC100000)
		return true;

	if (sub.prefix >= 16 && (sub.network & 0xFFFF0000) == 0xC0A80000)
		return true;

	return false;
}

function subnet_overlap(a, b) {
	return a.network <= b.broadcast && b.network <= a.broadcast;
}

function dhcp_effective(section) {
	let start = int(section?.start ?? 100);
	let limit = int(section?.limit ?? 150);
	let leasetime = section?.leasetime ?? '12h';

	return { start: start, limit: limit, leasetime: leasetime };
}

function ipv4_range_of_status(entry) {
	let prefix = int(entry.mask ?? 32);
	return parse_cidr(`${entry.address}/${prefix}`);
}

function find_ipv4_in_status(status, sub) {
	let list = status?.['ipv4-address'] ?? [];

	for (let item in list) {
		if (item.address == int_to_ipv4(sub.address) && int(item.mask ?? 32) == sub.prefix)
			return true;
	}

	return false;
}

function valid_leasetime(s) {
	if (type(s) != 'string')
		return false;

	return match(s, /^(infinite|[0-9]+[smhdw]?)$/) != null;
}

// ---- Pending transaction state -----------------------------------------

function state_field(name) {
	let s = read_text(PENDING_DIR + '/' + name);
	return s == null ? null : trim(s);
}

function pending_summary() {
	if (!exists(PENDING_DIR))
		return null;

	let id = state_field('id');
	let state = state_field('state');

	if (!id || !state)
		return null;

	let deadline = state_field('deadline');
	let remaining = null;

	if (deadline != null) {
		remaining = int(deadline) - time();
		if (remaining < 0)
			remaining = 0;
	}

	return {
		id: id,
		kind: state_field('kind') ?? 'lan',
		target: state_field('target') ?? 'lan',
		phase: state == 'pending' ? 'pending_confirm' : state,
		deadline: deadline != null ? int(deadline) : null,
		remaining: remaining,
		timeout: state_field('timeout') != null ? int(state_field('timeout')) : null,
		old_host: state_field('old_host'),
		new_host: state_field('new_host'),
		old_cidr: state_field('old_cidr'),
		new_cidr: state_field('new_cidr'),
		needs_final: state_field('needs_final') == '1'
	};
}

function read_conflict() {
	let raw = read_text(STATE_DIR + '/conflict');

	if (raw == null || trim(raw) == '')
		return null;

	let parts = split(trim(raw), '|');

	return { time: int(parts[0] ?? 0), phase: parts[1] ?? '', kind: parts[2] ?? '', target: parts[3] ?? '' };
}

function run_txn_helper(action, id) {
	return run_cmd(TXN_HELPER + ' ' + action + ' ' + shell_quote(id) + ' 2>&1');
}

function timeout_from_arg(value) {
	let t = int(value ?? 0);

	if (t <= 0)
		t = DEFAULT_TIMEOUT;

	if (t < MIN_TIMEOUT)
		t = MIN_TIMEOUT;

	if (t > MAX_TIMEOUT)
		t = MAX_TIMEOUT;

	return t;
}

// ---- Read model ---------------------------------------------------------

function runtime_interfaces() {
	let list = null;

	/* netifd may be momentarily rebuilding its dump while reloading after a
	 * just-confirmed transaction or config restore; retry briefly before
	 * degrading the page to the runtime-unavailable state. */
	for (let i = 0; i < 3; i++) {
		let dump = ubus_json('network.interface dump');
		list = dump?.interface;
		if (type(list) == 'array') break;
		run_cmd('sleep 1');
	}

	if (type(list) != 'array')
		return { ok: false, error: 'network.interface dump 不可用', list: [], map: {} };

	let map = {};

	for (let i in list)
		if (i.interface)
			map[i.interface] = i;

	return { ok: true, list: list, map: map };
}

function interface_summary(name, cfg, rt) {
	let ipv4 = [];

	for (let a in (rt?.['ipv4-address'] ?? []))
		push(ipv4, `${a.address}/${a.mask}`);

	let route = rt?.route ?? [];
	let gateway = null;

	for (let r in route)
		if (r.target == '0.0.0.0' && r.mask == 0) {
			gateway = r.nexthop ?? null;
			break;
		}

	let sub = cidr_of_lan(cfg, cfg.netmask);

	return {
		name: name,
		proto: cfg.proto ?? null,
		device: cfg.device ?? null,
		up: rt ? rt.up === true : false,
		pending: rt ? rt.pending === true : false,
		l3_device: rt?.l3_device ?? null,
		ipv4: ipv4,
		gateway: gateway,
		dns: rt?.['dns-server'] ?? [],
		ipv6: map(rt?.['ipv6-address'] ?? [], a => `${a.address}/${a.prefix ?? a.mask ?? 128}`),
		config_ipaddr: sub?.cidr ?? as_array(cfg.ipaddr)[0] ?? null,
		metric: cfg.metric != null && cfg.metric != '' ? int(cfg.metric) : null,
		config_gateway: cfg.gateway ?? null,
		config_dns: as_array(cfg.dns),
		username: cfg.username ?? null,
		has_password: type(cfg.password) == 'string' && cfg.password != ''
	};
}

function wifi_usage_by_network() {
	let usage = {};
	let wl = read_config('wireless');

	for (let k in wl) {
		let sec = wl[k];

		if (sec['.type'] != 'wifi-iface')
			continue;

		for (let n in as_array(sec.network)) {
			if (type(n) != 'string')
				continue;

			if (!usage[n])
				usage[n] = [];

			push(usage[n], {
				section: k,
				ssid: sec.ssid ?? '',
				disabled: sec.disabled == '1'
			});
		}
	}

	return usage;
}

function build_lan_view(cfg, dhcp_cfg, rt, usage, bridge) {
	let sub = cidr_of_lan(cfg, cfg.netmask);
	let d = dhcp_cfg ?? {};
	let dhcp = dhcp_effective(d);

	if (sub != null) {
		let start = sub.network + dhcp.start;
		let end = start + dhcp.limit - 1;
		dhcp.start_addr = int_to_ipv4(start);
		dhcp.end_addr = int_to_ipv4(end);
	}

	return {
		name: LAN,
		title: '主网络',
		primary: true,
		zone: null,
		proto: cfg.proto ?? null,
		device: cfg.device ?? null,
		ipaddr: sub?.cidr ?? null,
		prefix: sub?.prefix ?? null,
		up: rt ? rt.up === true : false,
		editable: (cfg.proto ?? '') == 'static' && sub != null && (cfg.device ?? '') != '' && (cfg.device ?? '') != 'lo',
		dhcp: {
			enabled: d.ignore != '1',
			start: dhcp.start,
			limit: dhcp.limit,
			leasetime: dhcp.leasetime,
			start_addr: dhcp.start_addr ?? null,
			end_addr: dhcp.end_addr ?? null
		},
		ipv6: {
			enabled: cfg.ip6assign != null && cfg.ip6assign != '',
			prefix_len: int(cfg.ip6assign ?? 0) || null,
			ra: (d.ra ?? 'disabled') != 'disabled',
			dhcpv6: (d.dhcpv6 ?? 'disabled') != 'disabled'
		},
		ssids: usage[LAN] ?? [],
		bridge_members: bridge?.['bridge-members'] ?? []
	};
}

function dns_array_equal(a, b) {
	if (length(a ?? []) != length(b ?? []))
		return false;

	let i = 0;

	for (let item in (a ?? [])) {
		if (item != (b ?? [])[i])
			return false;
		i++;
	}

	return true;
}

function parse_dns_input(value) {
	let list = [];
	let tokens = split(trim(`${value ?? ''}`), ' ');

	for (let token in tokens) {
		for (let part in split(token, ',')) {
			let p = trim(part);

			if (p == '')
				continue;

			let ip = ipv4_to_int(p);

			if (ip == null)
				return fail('invalid_dns', `DNS 地址不是合法 IPv4：${p}`);

			let first = (ip >> 24) & 0xFF;

			if (first == 0 || first == 127 || first >= 224)
				return fail('invalid_dns', `DNS 地址不可用：${p}`);

			push(list, p);
		}
	}

	return { ok: true, list: list };
}

function dhcp_dns_list(sec) {
	let out = [];

	for (let opt in as_array(sec?.dhcp_option)) {
		if (type(opt) != 'string' || substr(opt, 0, 2) != '6,')
			continue;

		let parts = split(opt, ',');

		for (let i = 1; i < length(parts); i++) {
			let p = trim(parts[i]);

			if (p != '')
				push(out, p);
		}
	}

	return out;
}

function dhcp_compile_options(sec, dnsList) {
	let out = [];

	for (let opt in as_array(sec?.dhcp_option))
		if (type(opt) == 'string' && substr(opt, 0, 2) != '6,')
			push(out, opt);

	if (length(dnsList) > 0) {
		let opt = '6';

		for (let d in dnsList)
			opt += ',' + d;

		push(out, opt);
	}

	return out;
}

function find_mac(list, mac) {
	for (let item in list)
		if (item == mac)
			return true;

	return false;
}

function parse_mac_list(value) {
	let list = [];
	let tokens = split(trim(`${value ?? ''}`), ' ');

	for (let token in tokens) {
		for (let part in split(token, ',')) {
			let p = trim(part);

			if (p == '')
				continue;

			if (match(p, /^[0-9A-Fa-f]{2}([:-][0-9A-Fa-f]{2}){5}$/) == null)
				return fail('invalid_mac', `MAC 地址格式无效：${p}`);

			let mac = lc(replace(p, '-', ':'));

			if (mac == '00:00:00:00:00:00' || mac == 'ff:ff:ff:ff:ff:ff' || index('13579bdf', substr(mac, 1, 1)) >= 0)
				return fail('invalid_mac', `不能使用组播、全零或广播 MAC：${p}`);

			if (find_mac(list, mac))
				return fail('invalid_mac', `MAC 地址重复：${p}`);

			push(list, mac);
		}
	}

	if (length(list) == 0)
		return fail('invalid_mac', '至少填写一个 MAC 地址');

	return { ok: true, list: list };
}

function dhcp_host_list(dhcpCfg) {
	let out = [];

	for (let k in dhcpCfg) {
		let sec = dhcpCfg[k];

		if (sec['.type'] == 'host')
			push(out, {
				section: k,
				name: sec.name ?? '',
				macs: as_array(sec.mac),
				ip: sec.ip ?? ''
			});
	}

	return out;
}

function read_dhcp_leases() {
	let raw = read_text('/tmp/dhcp.leases');

	if (raw == null)
		return [];

	let out = [];

	for (let line in split(raw, '\n')) {
		let t = trim(line);

		if (t == '')
			continue;

		let parts = split(t, ' ');

		if (length(parts) < 4)
			continue;

		push(out, {
			expires: int(parts[0]),
			mac: parts[1],
			ip: parts[2],
			hostname: parts[3] == '*' ? '' : parts[3]
		});
	}

	return out;
}

function dnsmasq_section(dhcpCfg) {
	for (let k in dhcpCfg)
		if (dhcpCfg[k]['.type'] == 'dnsmasq')
			return k;
	return null;
}

function get_dns_state(dhcpCfg, dohCfg) {
	let dk = dnsmasq_section(dhcpCfg);
	let dm = dk != null ? dhcpCfg[dk] : {};
	let main = null;
	let inst = null;
	let insts = [];

	for (let k in dohCfg) {
		let sec = dohCfg[k];
		if (sec['.type'] == 'main') main = sec;
		if (sec['.type'] == 'https-dns-proxy') { inst = sec; push(insts, sec); }
	}

	let dohEnabled = main != null && main.nm_enabled == '1';
	let servers = [];

	for (let v in as_array(dm.server))
		if (type(v) == 'string' && index(v, '/') < 0)
			push(servers, v);

	let mode = 'auto';

	if (dohEnabled)
		mode = 'doh';
	else if ((dm.noresolv ?? '') == '1' && length(servers) > 0)
		mode = 'custom';

	return {
		mode: mode,
		servers: mode == 'custom' ? servers : [],
		doh: {
			enabled: dohEnabled,
			url: inst != null ? (inst.resolver_url ?? '') : '',
			bootstrap: inst != null ? (inst.bootstrap_dns ?? '') : ''
		},
		doh_available: fs.stat('/usr/sbin/https-dns-proxy') != null,
		doh_instances: length(insts)
	};
}

function build_doh_config(url, bootstrap) {
	return "config main 'config'\n"
		+ "\toption nm_enabled '1'\n"
		+ "\toption dnsmasq_config_update '*'\n"
		+ "\toption force_dns '0'\n"
		+ "\toption notrack_dns '0'\n"
		+ "\toption force_ip_family 'auto'\n"
		+ "\toption listen_addr '127.0.0.1'\n"
		+ "\toption user 'nobody'\n"
		+ "\toption group 'nogroup'\n"
		+ "\n"
		+ "config https-dns-proxy 'nm_doh'\n"
		+ "\toption resolver_url '" + url + "'\n"
		+ "\toption bootstrap_dns '" + bootstrap + "'\n"
		+ "\toption listen_port '5053'\n";
}

function runtime_devices() {
	for (let i = 0; i < 3; i++) {
		let d = ubus_json('network.device status');
		if (type(d) == 'object')
			return d;
		run_cmd('sleep 1');
	}
	return {};
}

function build_overview() {
	let netCfg = read_config('network');
	let dhcpCfg = read_config('dhcp');
	let fwCfg = read_config('firewall');
	let wirelessUsage = wifi_usage_by_network();
	let zones = zone_of_network(fwCfg);
	let rt = runtime_interfaces();
	let devData = runtime_devices();
	let ifaces = interface_sections(netCfg);
	let runtimeMap = rt.map ?? {};
	let lanCfg = ifaces[LAN] ?? null;
	let lan = lanCfg && lanCfg['.type'] == 'interface'
		? build_lan_view(lanCfg, dhcpCfg[LAN] ?? null, runtimeMap[LAN] ?? null, wirelessUsage, devData['br-lan'] ?? devData[lanCfg.device] ?? null)
		: null;

	if (lan) {
		lan.zone = zones[LAN] ?? null;
		lan.runtime_ipv4 = [];
		lan.dhcp.dns = dhcp_dns_list(dhcpCfg[LAN] ?? null);

		for (let a in (runtimeMap[LAN]?.['ipv4-address'] ?? []))
			push(lan.runtime_ipv4, `${a.address}/${a.mask}`);

		lan.runtime_ipv6 = [];

		for (let a in (runtimeMap[LAN]?.['ipv6-address'] ?? []))
			push(lan.runtime_ipv6, `${a.address}/${a.prefix ?? a.mask ?? 128}`);

		for (let a in (runtimeMap[LAN]?.['ipv6-prefix-assignment'] ?? []))
			push(lan.runtime_ipv6, `${a.address}/${a.mask ?? 64}`);
	}

	// Local networks: non-WAN interface sections. The first slice only edits
	// the main LAN; other local networks remain read-only.
	let local = [];
	let wan = [];

	for (let name in ifaces) {
		let cfg = ifaces[name];
		let zone = zones[name] ?? null;

		if (name == 'loopback' || (cfg.device ?? '') == 'lo')
			continue;

		if (zone == 'wan') {
			let s = interface_summary(name, cfg, runtimeMap[name] ?? null);

			s.zone = zone;
			s.editable = s.proto == 'dhcp' || s.proto == 'static' || s.proto == 'pppoe';
			push(wan, s);
			continue;
		}

		if (name == LAN && lan != null) {
			push(local, lan);
			continue;
		}

		let other = interface_summary(name, cfg, runtimeMap[name] ?? null);
		other.zone = zone;
		other.primary = false;

		let sub = cidr_of_lan(cfg, cfg.netmask);
		other.title = name;
		other.ipaddr = sub?.cidr ?? null;
		other.prefix = sub?.prefix ?? null;
		other.editable = name != LAN && sub != null && other.proto == 'static' && zone != 'wan';
		other.ssids = wirelessUsage[name] ?? [];

		let dsec = dhcpCfg[name] ?? null;

		if (sub != null && dsec != null) {
			let e = dhcp_effective(dsec);
			let st = sub.network + e.start;
			other.dhcp = {
				enabled: dsec.ignore != '1',
				start: e.start, limit: e.limit, leasetime: e.leasetime,
				start_addr: int_to_ipv4(st), end_addr: int_to_ipv4(st + e.limit - 1),
				dns: dhcp_dns_list(dsec)
			};
		}

		push(local, other);
	}

	// Configured bridge devices (UCI config device + type bridge).
	let bridges = [];

	for (let bsec in netCfg) {
		let b = netCfg[bsec];

		if (b['.type'] != 'device' || b.type != 'bridge' || type(b.name) != 'string')
			continue;

		let ports = as_array(b.ports);
		let users = [];
		let rtb = devData[b.name] ?? null;

		for (let ni in ifaces)
			if ((ifaces[ni].device ?? '') == b.name)
				push(users, ni);

		push(bridges, {
			section: bsec,
			name: b.name,
			ports: ports,
			runtime_members: rtb?.['bridge-members'] ?? ports,
			up: rtb ? rtb.up === true : false,
			carrier: rtb ? rtb.carrier === true : false,
			stp: b.stp == '1' || b.stp === true,
			used_by: users,
			editable: true
		});
	}

	let vlans = [];

	for (let vsec in netCfg) {
		let v = netCfg[vsec];

		if (v['.type'] != 'device' || v.type != '8021q' || type(v.name) != 'string')
			continue;

		let users = [];
		for (let ni in ifaces)
			if ((ifaces[ni].device ?? '') == v.name)
				push(users, ni);

		push(vlans, {
			section: vsec, name: v.name, ifname: v.ifname ?? '', vid: v.vid != null ? int(v.vid) : null,
			used_by: users, editable: true
		});
	}

	let zoneViews = [];
	let fwForwardings = [];

	for (let fk in fwCfg) {
		let f = fwCfg[fk];

		if (f['.type'] == 'forwarding')
			push(fwForwardings, { section: fk, src: f.src ?? null, dest: f.dest ?? null });
	}

	for (let zk in fwCfg) {
		let z = fwCfg[zk];

		if (z['.type'] == 'zone' && type(z.name) == 'string') {
			let allowWan = z.name == 'wan';

			for (let f in fwForwardings)
				if (f.src == z.name && f.dest == 'wan')
					allowWan = true;

			push(zoneViews, {
				section: zk, name: z.name, networks: as_array(z.network),
				input: z.input ?? 'REJECT', output: z.output ?? 'ACCEPT', forward: z.forward ?? 'REJECT',
				masq: z.masq == '1' || z.masq === true,
				mtu_fix: z.mtu_fix == '1' || z.mtu_fix === true,
				allow_wan: allowWan
			});
		}
	}

	let fwRedirects = [];
	let fwDmz = { enabled: false, dest_ip: '', section: null };

	for (let rk in fwCfg) {
		let r = fwCfg[rk];

		if (r['.type'] != 'redirect')
			continue;

		if (rk == 'nm_dmz') {
			fwDmz = { enabled: r.enabled != '0', dest_ip: r.dest_ip ?? '', section: rk };
			continue;
		}

		push(fwRedirects, {
			section: rk, name: r.name ?? '', proto: r.proto ?? 'tcp',
			src: r.src ?? 'wan', dest: r.dest ?? 'lan',
			src_dport: r.src_dport ?? '', dest_port: r.dest_port ?? '',
			dest_ip: r.dest_ip ?? '', enabled: r.enabled != '0'
		});
	}

	// Ports: devices from netifd status, excluding WiFi and bridges.
	let owner = {};
	let bridgeOf = {};

	for (let name in ifaces) {
		let cfg = ifaces[name];
		let dev = cfg.device;

		if (type(dev) == 'string' && dev != '' && !owner[dev])
			owner[dev] = name;

		let ds = devData[dev];

		if (ds?.['bridge-members']) {
			for (let m in ds['bridge-members']) {
				bridgeOf[m] = dev;
				if (!owner[m])
					owner[m] = name;
			}
		}
	}

	let portNames = [];
	let portSeen = {};

	for (let n in devData) {
		push(portNames, n);
		portSeen[n] = true;
	}

	// netifd drops unreferenced DSA ports from network.device status after a
	// port leaves a bridge; include them from sysfs so they can be re-assigned.
	let sysNames = [];
	try { sysNames = fs.lsdir('/sys/class/net') ?? []; } catch (e) {}
	for (let n in sysNames) {
		if (portSeen[n] || n == 'lo' || n == 'eth0' || match(n, /^(lan|wan|pon|eth|sfp)[0-9]+$/) == null)
			continue;
		let isBridge = false;
		for (let b in bridges) if (b.name == n) isBridge = true;
		if (isBridge) continue;
		push(portNames, n);
		portSeen[n] = true;
	}

	sort(portNames);

	let ports = [];

	for (let n in portNames) {
		let d = devData[n];
		let dt = d != null ? (d.devtype ?? null) : null;

		if (dt == 'loopback' || dt == 'wlan' || dt == 'bridge')
			continue;

		let missing = d == null;
		let carrier = missing ? read_text('/sys/class/net/' + n + '/carrier') == '1' : d.carrier === true;

		push(ports, {
			name: n,
			devtype: missing ? 'unknown' : dt,
			up: missing ? true : d.up === true,
			carrier: carrier,
			speed: missing ? null : (d.speed ?? null),
			owner: owner[n] ?? null,
			bridge: bridgeOf[n] ?? null,
			role: owner[n] == null ? 'unassigned' : (zones[owner[n]] ?? '') == 'wan' ? 'wan' : (zones[owner[n]] ?? '') == 'lan' ? 'lan' : 'other',
			internal: n == 'eth0' && !owner[n]
		});
	}

	return {
		ok: true,
		revision: config_revision(),
		runtime_ok: rt.ok === true,
		runtime_error: rt.ok ? null : rt.error,
		lan: lan,
		networks: local,
		wan: wan,
		ports: ports,
		bridges: bridges,
		vlans: vlans,
		zones: zoneViews,
		firewall: { zones: zoneViews, redirects: fwRedirects, dmz: fwDmz },
		dns: get_dns_state(dhcpCfg, read_config('https-dns-proxy')),
		reservations: dhcp_host_list(dhcpCfg),
		leases: read_dhcp_leases(),
		task: pending_summary(),
		conflict: read_conflict()
	};
}

// ---- Write validation / apply ------------------------------------------

function validate_lan_change(netCfg, dhcpCfg, a, rtMap) {
	let lan = netCfg[LAN];

	if (!lan || lan['.type'] != 'interface')
		return fail('unsupported', '找不到主网络接口 lan');

	if ((lan.proto ?? '') != 'static')
		return fail('unsupported', '当前版本只支持 static 协议的 lan 接口');

	let current = cidr_of_lan(lan, lan.netmask);

	if (current == null)
		return fail('unsupported', '无法解析当前 LAN 地址');

	let wanted = parse_cidr(a.ipaddr ?? '');

	if (wanted == null)
		return fail('invalid_ipaddr', 'LAN 地址必须是 IPv4 CIDR，例如 192.168.105.1/24');

	if (wanted.prefix < 8 || wanted.prefix > 29)
		return fail('invalid_prefix', 'LAN 前缀长度须在 8–29 之间');

	if (!is_rfc1918_subnet(wanted))
		return fail('invalid_subnet', 'LAN 子网必须位于 RFC1918 私有地址范围（10/8、172.16/12、192.168/16）');

	if (wanted.address == wanted.network || wanted.address == wanted.broadcast)
		return fail('invalid_ipaddr', 'LAN 地址不能是子网地址或广播地址');

	let start = ipv4_to_int(a.dhcp_start ?? '');
	let end = ipv4_to_int(a.dhcp_end ?? '');

	if (start == null || end == null)
		return fail('invalid_dhcp_range', 'DHCP 起始/结束地址必须是合法 IPv4 地址');

	if (start > end)
		return fail('invalid_dhcp_range', 'DHCP 起始地址不能大于结束地址');

	if ((start & wanted.mask) != wanted.network || (end & wanted.mask) != wanted.network)
		return fail('invalid_dhcp_range', 'DHCP 地址池必须完全位于新 LAN 子网内');

	if (start == wanted.network || start == wanted.broadcast || end == wanted.broadcast)
		return fail('invalid_dhcp_range', 'DHCP 地址池不能包含子网地址或广播地址');

	if (start <= wanted.address && wanted.address <= end)
		return fail('dhcp_range_conflict', 'DHCP 地址池不能包含路由器 LAN 地址');

	let limit = end - start + 1;

	if (limit > 4096)
		return fail('dhcp_range_too_large', 'DHCP 地址池最多 4096 个地址');

	if (!valid_leasetime(a.leasetime))
		return fail('invalid_leasetime', 'DHCP 租期格式无效（如 12h、1d 或 infinite）');

	// Conflict checks: other static interface subnets and runtime addresses.
	let others = [];

	for (let name in netCfg) {
		let sec = netCfg[name];

		if (name == LAN || sec['.type'] != 'interface')
			continue;

		for (let value in as_array(sec.ipaddr)) {
			let sub = parse_cidr(value);

			if (sub != null)
				push(others, { name: name, sub: sub });
		}
	}

	for (let o in others)
		if (subnet_overlap(wanted, o.sub))
			return fail('subnet_conflict', `新 LAN 子网与接口 ${o.name} 的地址 ${o.sub.cidr} 重叠`, { conflict: o.name });

	for (let name in rtMap) {
		if (name == LAN)
			continue;

		let list = rtMap[name]?.['ipv4-address'] ?? [];

		for (let item in list) {
			let sub = ipv4_range_of_status(item);

			if (sub != null && subnet_overlap(wanted, sub))
				return fail('subnet_conflict', `新 LAN 子网与接口 ${name} 的运行地址 ${sub.cidr} 重叠`, { conflict: name });
		}
	}

	let startOffset = start - wanted.network;

	if (startOffset <= 0)
		return fail('invalid_dhcp_range', 'DHCP 起始地址不能是子网地址');

	return {
		ok: true,
		current: current,
		ipaddr: wanted.cidr,
		address: wanted,
		dhcp_start_offset: startOffset,
		dhcp_limit: limit,
		dhcp_start_ip: int_to_ipv4(start),
		dhcp_end_ip: int_to_ipv4(end),
		leasetime: a.leasetime
	};
}

function apply_lan_uci(plan) {
	let c = uci.cursor();

	if (!c.load('network'))
		die('无法读取 network 配置');

	c.set('network', LAN, 'ipaddr', plan.ipaddr);
	c.delete('network', LAN, 'netmask');

	if (!c.commit('network'))
		die('提交 network 配置失败');

	if (!c.load('dhcp'))
		die('无法读取 dhcp 配置');

	c.set('dhcp', LAN, 'start', plan.dhcp_start_offset);
	c.set('dhcp', LAN, 'limit', plan.dhcp_limit);
	c.set('dhcp', LAN, 'leasetime', plan.leasetime);

	if (plan.dhcp_enabled)
		c.delete('dhcp', LAN, 'ignore');
	else
		c.set('dhcp', LAN, 'ignore', '1');

	c.delete('dhcp', LAN, 'dhcp_option');

	for (let opt in plan.dhcp_options)
		c.list_append('dhcp', LAN, 'dhcp_option', opt);

	if (!c.commit('dhcp'))
		die('提交 dhcp 配置失败');
}

function add_lan_alias(cidr) {
	let c = uci.cursor();

	if (!c.load('network'))
		die('无法读取 network 配置');

	c.list_append('network', LAN, 'ipaddr', cidr);

	if (!c.commit('network'))
		die('提交临时 LAN 地址失败');
}

function reload_network_and_dhcp() {
	run_cmd('/bin/ubus call network reload >/dev/null 2>&1');
	run_cmd('/etc/init.d/dnsmasq reload >/dev/null 2>&1');
	run_cmd('[ -x /etc/init.d/firewall ] && /etc/init.d/firewall reload >/dev/null 2>&1');
	run_cmd('[ -x /etc/init.d/odhcpd ] && /etc/init.d/odhcpd reload >/dev/null 2>&1');
	/* Dropbear may bind the interface's primary address when restarted by
	 * netifd hotplug; re-bind it to the restored/new primary address. */
	run_cmd('[ -x /etc/init.d/dropbear ] && /etc/init.d/dropbear restart >/dev/null 2>&1');
}

function verify_lan_runtime(sub) {
	for (let i = 0; i < 12; i++) {
		let st = ubus_json('network.interface.' + LAN + ' status');

		if (st != null && st.up === true && find_ipv4_in_status(st, sub))
			return true;

		run_cmd('sleep 1');
	}

	return false;
}

function sync_doh_service() {
	if (fs.stat('/etc/init.d/https-dns-proxy') == null)
		return;

	let want = trim(run_cmd('uci -q get https-dns-proxy.config.nm_enabled 2>/dev/null') ?? '');

	if (want == '1') {
		run_cmd('/etc/init.d/https-dns-proxy enable >/dev/null 2>&1');
		run_cmd('/etc/init.d/https-dns-proxy restart >/dev/null 2>&1');
	}
	else {
		run_cmd('/etc/init.d/https-dns-proxy stop >/dev/null 2>&1');
		run_cmd('/etc/init.d/https-dns-proxy disable >/dev/null 2>&1');
	}
}

function restore_own_files(beforeNetwork, beforeDhcp, beforeFirewall, beforeDoh) {
	try {
		fs.writefile(NETWORK_FILE, beforeNetwork);
		fs.writefile(DHCP_FILE, beforeDhcp);

		if (beforeFirewall != null)
			fs.writefile(FIREWALL_FILE, beforeFirewall);

		if (beforeDoh != null) {
			fs.writefile(DOH_FILE, beforeDoh);
			sync_doh_service();
		}

		reload_network_and_dhcp();
	}
	catch (e) {
	}
}

function start_wait_script(id) {
	/* Detach from rpcd: setsid + all descriptors redirected. */
	run_cmd(`setsid ${TXN_WAIT} ${shell_quote(id)} </dev/null >/dev/null 2>&1 &`);
}

function validate_wan_change(netCfg, a, rtMap, zones) {
	let name = type(a.name) == 'string' ? trim(a.name) : '';
	let sec = netCfg[name];

	if (name == '' || !sec || sec['.type'] != 'interface' || (zones[name] ?? null) != 'wan')
		return fail('wan_not_found', '请选择一个 WAN 接口');

	let curProto = sec.proto ?? '';
	let proto = type(a.proto) == 'string' ? a.proto : '';

	if (proto != 'dhcp' && proto != 'static' && proto != 'pppoe')
		return fail('invalid_wan_proto', 'WAN 连接方式必须是 DHCP、静态地址或 PPPoE');

	if (curProto != 'dhcp' && curProto != 'static' && curProto != 'pppoe')
		return fail('wan_not_editable', `WAN 接口 ${name} 当前协议为 ${curProto}，不在本轮配置范围`);

	let plan = { ok: true, name: name, proto: proto };

	if (proto == 'dhcp') {
		plan.no_change = curProto == 'dhcp';
		return plan;
	}

	if (proto == 'static') {
		let sub = parse_cidr(a.ipaddr ?? '');

		if (sub == null)
			return fail('invalid_wan_ipaddr', '静态 WAN 地址必须是 IPv4 CIDR，例如 203.0.113.2/24');

		if (sub.prefix < 1 || sub.prefix > 30)
			return fail('invalid_prefix', 'WAN 前缀长度须在 1–30 之间');

		let first = (sub.address >> 24) & 0xFF;
		let second = (sub.address >> 16) & 0xFF;

		if (first == 0 || first == 127 || first >= 224 || (first == 169 && second == 254))
			return fail('invalid_wan_ipaddr', 'WAN 地址不能使用保留、回环、链路本地或组播地址');

		if (sub.address == sub.network || sub.address == sub.broadcast)
			return fail('invalid_wan_ipaddr', 'WAN 地址不能是子网地址或广播地址');

		let gw = ipv4_to_int(a.gateway ?? '');

		if (gw == null || (gw & sub.mask) != sub.network || gw == sub.network
			|| gw == sub.broadcast || gw == sub.address)
			return fail('invalid_gateway', 'WAN 网关必须是同一子网内的可用 IPv4 地址，且不能等于 WAN 地址');

		let dns = parse_dns_input(a.dns ?? '');

		if (!dns.ok)
			return dns;

		for (let other in netCfg) {
			if (other == name || netCfg[other]['.type'] != 'interface')
				continue;

			for (let value in as_array(netCfg[other].ipaddr)) {
				let os = parse_cidr(value);

				if (os != null && subnet_overlap(sub, os))
					return fail('subnet_conflict', `新 WAN 子网与接口 ${other} 的地址 ${os.cidr} 重叠`, { conflict: other });
			}
		}

		for (let other in rtMap) {
			if (other == name)
				continue;

			for (let item in (rtMap[other]?.['ipv4-address'] ?? [])) {
				let os = ipv4_range_of_status(item);

				if (os != null && subnet_overlap(sub, os))
					return fail('subnet_conflict', `新 WAN 子网与接口 ${other} 的运行地址 ${os.cidr} 重叠`, { conflict: other });
			}
		}

		let curSub = cidr_of_lan(sec, sec.netmask);
		let currentDns = as_array(sec.dns);

		plan.no_change = curProto == 'static' && curSub != null && curSub.cidr == sub.cidr
			&& (sec.gateway ?? '') == int_to_ipv4(gw) && dns_array_equal(currentDns, dns.list);
		plan.ipaddr = sub.cidr;
		plan.address = sub.address;
		plan.prefix = sub.prefix;
		plan.gateway = int_to_ipv4(gw);
		plan.dns = dns.list;

		return plan;
	}

	/* PPPoE */
	let username = trim(`${a.username ?? ''}`);

	if (username == '' || length(username) > 128)
		return fail('invalid_pppoe_username', 'PPPoE 用户名不能为空，且不超过 128 字节');

	for (let i = 0; i < length(username); i++) {
		let c = ord(username, i);

		if (c < 32 || c == 127)
			return fail('invalid_pppoe_username', 'PPPoE 用户名不能包含控制字符');
	}

	let password = `${a.password ?? ''}`;

	if (password != '') {
		if (length(password) > 256)
			return fail('invalid_pppoe_password', 'PPPoE 密码不超过 256 字节');

		for (let i = 0; i < length(password); i++) {
			let c = ord(password, i);

			if (c == 0 || c == 10 || c == 13)
				return fail('invalid_pppoe_password', 'PPPoE 密码不能包含 NUL 或换行');
		}
	}

	let hasPassword = curProto == 'pppoe' && type(sec.password) == 'string' && sec.password != '';

	if (password == '' && !hasPassword)
		return fail('password_required', '首次配置 PPPoE 必须填写密码');

	plan.no_change = curProto == 'pppoe' && (sec.username ?? '') == username && password == '';
	plan.username = username;
	plan.password = password == '' ? null : password;
	return plan;
}

function apply_wan_uci(plan) {
	let c = uci.cursor();

	if (!c.load('network'))
		die('无法读取 network 配置');

	c.set('network', plan.name, 'proto', plan.proto);

	if (plan.proto == 'static') {
		c.set('network', plan.name, 'ipaddr', plan.ipaddr);
		c.delete('network', plan.name, 'netmask');
		c.set('network', plan.name, 'gateway', plan.gateway);
		c.delete('network', plan.name, 'dns');

		for (let d in plan.dns)
			c.list_append('network', plan.name, 'dns', d);

		c.delete('network', plan.name, 'username');
		c.delete('network', plan.name, 'password');
	}
	else if (plan.proto == 'pppoe') {
		c.delete('network', plan.name, 'ipaddr');
		c.delete('network', plan.name, 'netmask');
		c.delete('network', plan.name, 'gateway');
		c.delete('network', plan.name, 'dns');
		c.set('network', plan.name, 'username', plan.username);

		if (plan.password != null)
			c.set('network', plan.name, 'password', plan.password);
	}
	else {
		c.delete('network', plan.name, 'ipaddr');
		c.delete('network', plan.name, 'netmask');
		c.delete('network', plan.name, 'gateway');
		c.delete('network', plan.name, 'dns');
		c.delete('network', plan.name, 'username');
		c.delete('network', plan.name, 'password');
	}

	if (!c.commit('network'))
		die('提交 WAN 配置失败');
}

function verify_wan_runtime(name, proto) {
	for (let i = 0; i < 12; i++) {
		let dump = ubus_json('network.interface dump');
		let found = null;

		for (let it in (dump?.interface ?? []))
			if (it.interface == name) {
				found = it;
				break;
			}

		if (found != null && found.proto == proto)
			return true;

		run_cmd('sleep 1');
	}

	return false;
}

// ---- ubus methods -------------------------------------------------------

/* Validate a DHCP host reservation against the current LAN subnet and
	 * existing host sections. section == '' means create a new named host. */
function validate_reservation_change(a, netCfg, dhcpCfg, section) {
		let lan = netCfg[LAN];
		let sub = lan ? cidr_of_lan(lan, lan.netmask) : null;

		if (sub == null)
			return fail('unsupported', '无法解析当前 LAN 子网，不能管理地址预留');

		let name = trim(`${a.name ?? ''}`);

		if (length(name) > 63)
			return fail('invalid_reservation_name', '名称不能超过 63 字节');

		for (let i = 0; i < length(name); i++) {
			let c = ord(name, i);

			if (c < 32 || c == 127 || c == 32)
				return fail('invalid_reservation_name', '名称不能包含空格或控制字符');
		}

		let macs = parse_mac_list(a.mac ?? '');

		if (!macs.ok)
			return macs;

		let ip = ipv4_to_int(a.ip ?? '');

		if (ip == null)
			return fail('invalid_reserved_ip', '预留地址必须是合法 IPv4 地址');

		if ((ip & sub.mask) != sub.network)
			return fail('invalid_reserved_ip', '预留地址必须位于当前 LAN 子网内');

		if (ip == sub.network || ip == sub.broadcast || ip == sub.address)
			return fail('invalid_reserved_ip', '预留地址不能是网络、广播或路由器地址');

		for (let k in dhcpCfg) {
			let h = dhcpCfg[k];

			if (h['.type'] != 'host' || k == section)
				continue;

			for (let m in macs.list)
				if (find_mac(as_array(h.mac), m))
					return fail('duplicate_reservation', `MAC ${m} 已有地址预留`, { section: k });

			if (h.ip != null && h.ip != '' && ipv4_to_int(h.ip) == ip)
				return fail('duplicate_reserved_ip', `IP ${a.ip} 已被其他地址预留使用`, { section: k });
		}

		let current = null;

		if (section != '' && dhcpCfg[section]?.['.type'] != 'host')
			return fail('reservation_not_found', '地址预留不存在');

		if (section != '' && dhcpCfg[section]?.['.type'] == 'host')
			current = dhcpCfg[section];

		let noChange = current != null && (current.name ?? '') == name
			&& (current.ip ?? '') == int_to_ipv4(ip) && dns_array_equal(as_array(current.mac), macs.list);

		return {
			ok: true,
			section: section,
			name: name,
			macs: macs.list,
			ip: int_to_ipv4(ip),
			no_change: noChange
		};
}

function commit_dhcp_transaction(req, kind, target, rawNetwork, rawDhcp, rawFirewall, applyFn, verifyFn, label, rawDoh) {
		let timeout = timeout_from_arg(req.args.timeout);
		let id = sprintf('%d', time());
		let tmpDir = STATE_DIR + '/.pending.new';
		let deadline = time() + timeout;

		try {
			run_cmd('rm -rf ' + shell_quote(tmpDir) + ' && mkdir -p ' + shell_quote(tmpDir) + ' && chmod 700 ' + shell_quote(STATE_DIR) + ' ' + shell_quote(tmpDir));
			fs.writefile(tmpDir + '/before.network', rawNetwork);
			fs.writefile(tmpDir + '/before.dhcp', rawDhcp);

			if (rawFirewall != null)
				fs.writefile(tmpDir + '/before.firewall', rawFirewall);

			if (rawDoh != null)
				fs.writefile(tmpDir + '/before.doh', rawDoh);

			fs.writefile(tmpDir + '/id', id);

			applyFn();

			let finalNetwork = read_text(NETWORK_FILE);
			let finalDhcp = read_text(DHCP_FILE);
			let finalFirewall = rawFirewall != null ? read_text(FIREWALL_FILE) : null;
			let finalDoh = rawDoh != null ? read_text(DOH_FILE) : null;

			if (finalNetwork == null || finalDhcp == null || (rawFirewall != null && finalFirewall == null)
				|| (rawDoh != null && finalDoh == null))
				die('无法保存修改后的最终快照');

			fs.writefile(tmpDir + '/final.network', finalNetwork);
			fs.writefile(tmpDir + '/final.dhcp', finalDhcp);

			if (finalFirewall != null)
				fs.writefile(tmpDir + '/final.firewall', finalFirewall);

			if (finalDoh != null)
				fs.writefile(tmpDir + '/final.doh', finalDoh);

			let expectedFirewall = rawFirewall != null ? finalFirewall : read_text(FIREWALL_FILE);
			let expectedDoh = rawDoh != null ? finalDoh : null;
			fs.writefile(tmpDir + '/expected.network', finalNetwork);
			fs.writefile(tmpDir + '/expected.dhcp', finalDhcp);
			if (expectedFirewall != null)
				fs.writefile(tmpDir + '/expected.firewall', expectedFirewall);
			if (expectedDoh != null)
				fs.writefile(tmpDir + '/expected.doh', expectedDoh);
			fs.writefile(tmpDir + '/state', 'pending');
			fs.writefile(tmpDir + '/deadline', sprintf('%d', deadline));
			fs.writefile(tmpDir + '/timeout', sprintf('%d', timeout));
			fs.writefile(tmpDir + '/kind', kind);
			fs.writefile(tmpDir + '/target', target);
			fs.writefile(tmpDir + '/needs_final', '0');

			if (exists(PENDING_DIR))
				die('已有的待确认事务目录未清理');

			if (!fs.rename(tmpDir, PENDING_DIR))
				die('无法保存待确认事务');

			start_wait_script(id);
			reload_network_and_dhcp();

			let up = run_cmd('pidof dnsmasq >/dev/null 2>&1 && echo nm_dnsmasq_up');

			if (index(up, 'nm_dnsmasq_up') < 0 || !verifyFn()) {
				let rb = run_txn_helper('rollback', id);
				req.reply(fail('apply_failed', `${label ?? 'DHCP'} 运行状态验证失败，已回滚到修改前配置`, {
					rolled_back: index(rb, 'OK') >= 0,
					revision: config_revision()
				}));
				return null;
			}

			let still = pending_summary();

			if (still == null || still.id != id || still.phase != 'pending_confirm') {
				req.reply(fail('apply_failed', '试用期在验证期间已结束，配置已自动回滚',
					{ rolled_back: true, revision: config_revision() }));
				return null;
			}

			req.reply({
				ok: true,
				status: 'pending_confirm',
				task: id,
				kind: kind,
				target: target,
				timeout: timeout,
				deadline: deadline,
				needs_final: false,
				revision: config_revision()
			});
		}
		catch (e) {
			run_cmd('rm -rf ' + shell_quote(tmpDir));
			restore_own_files(rawNetwork, rawDhcp, rawFirewall, rawDoh);

			if (exists(PENDING_DIR))
				run_cmd('rm -rf ' + shell_quote(PENDING_DIR));

			req.reply(fail('apply_failed', `应用 ${label ?? 'DHCP 地址预留'} 失败并已恢复：${e}`,
				{ rolled_back: true, revision: config_revision() }));
		}

		return null;
}

function parse_name_list(value) {
	let out = [];
	let tokens = split(trim(`${value ?? ''}`), ' ');

	for (let token in tokens) {
		for (let part in split(token, ',')) {
			let p = trim(part);

			if (p == '' || find_mac(out, p) || index(out, p) >= 0)
				continue;

			push(out, p);
		}
	}

	return out;
}

function current_zone_map(fwCfg) {
	return zone_of_network(fwCfg);
}

function bridge_names(netCfg) {
	let map = {};

	for (let k in netCfg) {
		let sec = netCfg[k];

		if (sec['.type'] == 'device' && sec.type == 'bridge' && type(sec.name) == 'string' && sec.name != '')
			map[sec.name] = k;
	}

	return map;
}

function validate_bridge_change(a, netCfg, devData, section) {
	let existing = null;
	let name = '';

	if (section != '') {
		existing = netCfg[section];

		if (!existing || existing['.type'] != 'device' || existing.type != 'bridge')
			return fail('bridge_not_found', '网桥不存在');

		name = existing.name ?? '';

		if (a.name != null && a.name != '' && a.name != name)
			return fail('bridge_rename_not_supported', '暂不支持修改已有网桥的名称');
	}
	else {
		name = trim(`${a.name ?? ''}`);

		if (match(name, /^[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}$/) == null)
			return fail('invalid_bridge_name', '网桥名称须为 1–15 个字母/数字/点/横线/下划线，且不能以符号开头');

		if (name == 'lo' || name == 'eth0')
			return fail('invalid_bridge_name', '网桥名称不可使用保留名 lo/eth0');

		if (netCfg[name] != null || devData[name] != null)
			return fail('bridge_name_exists', `名称 ${name} 已存在`);

		for (let k in netCfg) {
			let sec = netCfg[k];

			if (sec['.type'] == 'device' && sec.name == name)
				return fail('bridge_name_exists', `设备 ${name} 已存在`);
		}
	}

	let ports = parse_name_list(a.ports ?? '');

	if (length(ports) == 0)
		return fail('bridge_ports_required', '网桥至少需要一个端口');

	let otherPorts = {};
	let ifaceDevice = {};

	for (let k in netCfg) {
		let sec = netCfg[k];

		if (sec['.type'] == 'device' && sec.type == 'bridge' && k != section) {
			for (let p in as_array(sec.ports))
				otherPorts[p] = sec.name ?? k;
		}

		if (sec['.type'] == 'interface' && type(sec.device) == 'string')
			ifaceDevice[sec.device] = k;
	}

	let bridgeNames = bridge_names(netCfg);

	for (let port in ports) {
		let d = devData[port];

		if (d != null) {
			if ((d.devtype != 'dsa' && d.devtype != 'ethernet') || port == 'eth0')
				return fail('invalid_bridge_port', `端口 ${port} 不是可用的物理/以太端口`);
		}
		else if (fs.stat('/sys/class/net/' + port) == null || port == 'eth0'
			|| bridgeNames[port] != null || match(port, /^phy[0-9]+-ap[0-9]+$/) != null) {
			return fail('invalid_bridge_port', `端口 ${port} 不是可用的物理/以太端口`);
		}

		if (otherPorts[port] != null)
			return fail('port_in_use', `端口 ${port} 已被网桥 ${otherPorts[port]} 使用`, { port: port });

		if (ifaceDevice[port] != null)
			return fail('port_in_use', `端口 ${port} 已被接口 ${ifaceDevice[port]} 直接使用`, { port: port });
	}

	let stp = a.stp == '1' || a.stp === true || a.stp == 'true';
	let samePorts = existing != null && dns_array_equal(as_array(existing.ports), ports);
	let oldStp = existing != null && (existing.stp == '1' || existing.stp === true);

	return {
		ok: true,
		section: section,
		name: name,
		ports: ports,
		stp: stp,
		no_change: existing != null && samePorts && stp == oldStp
	};
}

function vlan_device_names(netCfg) {
	let map = {};

	for (let k in netCfg) {
		let sec = netCfg[k];
		if (sec['.type'] == 'device' && sec.type == '8021q' && type(sec.name) == 'string' && sec.name != '')
			map[sec.name] = { section: k, cfg: sec };
	}

	return map;
}

function validate_local_network_change(a, netCfg, dhcpCfg, rtMap, zones, zoneMap, section) {
	let existing = null;
	let name = '';

	if (section != '') {
		existing = netCfg[section];

		if (!existing || existing['.type'] != 'interface')
			return fail('interface_not_found', '网络接口不存在');

		if (section == LAN || section == 'loopback' || section == 'wan' || section == 'wan6' || section == 'wan2'
			|| (zoneMap[section] ?? '') == 'wan' || (existing.proto ?? '') != 'static')
			return fail('interface_not_editable', '只能编辑额外的静态本地网络接口；主网络和 WAN 使用各自的编辑入口');

		name = section;

		if (a.name != null && a.name != '' && a.name != section)
			return fail('interface_rename_not_supported', '暂不支持修改已有接口名称');
	}
	else {
		name = trim(`${a.name ?? ''}`);

		if (match(name, /^[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}$/) == null)
			return fail('invalid_interface_name', '接口名称须为 1–15 个字母/数字/点/横线/下划线，且不能以符号开头');

		if (name == 'loopback' || name == 'lan' || name == 'wan' || name == 'wan6' || name == 'wan2'
			|| netCfg[name] != null || dhcpCfg[name] != null)
			return fail('interface_name_exists', `接口或 DHCP 配置名称 ${name} 已存在`);
	}

	let device = trim(`${a.device ?? ''}`);
	let bridges = bridge_names(netCfg);
	let vlanDevs = vlan_device_names(netCfg);

	if (device == '' || (bridges[device] == null && vlanDevs[device] == null))
		return fail('invalid_device', '请选择一个已存在的网桥或 VLAN 设备作为接口设备（可先在“网桥与端口”创建）');

	for (let k in netCfg) {
		if (k != section && netCfg[k]['.type'] == 'interface' && (netCfg[k].device ?? '') == device)
			return fail('device_in_use', `网桥 ${device} 已被接口 ${k} 使用`, { conflict: k });
	}

	let sub = parse_cidr(a.ipaddr ?? '');

	if (sub == null)
		return fail('invalid_ipaddr', 'LAN 地址必须是 IPv4 CIDR，例如 192.168.120.1/24');

	if (sub.prefix < 8 || sub.prefix > 29)
		return fail('invalid_prefix', 'LAN 前缀长度须在 8–29 之间');

	if (!is_rfc1918_subnet(sub))
		return fail('invalid_subnet', '本地网络子网必须位于 RFC1918 私有地址范围');

	if (sub.address == sub.network || sub.address == sub.broadcast)
		return fail('invalid_ipaddr', 'LAN 地址不能是子网地址或广播地址');

	let start = ipv4_to_int(a.dhcp_start ?? '');
	let end = ipv4_to_int(a.dhcp_end ?? '');

	if (start == null || end == null)
		return fail('invalid_dhcp_range', 'DHCP 起始/结束地址必须是合法 IPv4 地址');

	if (start > end)
		return fail('invalid_dhcp_range', 'DHCP 起始地址不能大于结束地址');

	if ((start & sub.mask) != sub.network || (end & sub.mask) != sub.network)
		return fail('invalid_dhcp_range', 'DHCP 地址池必须完全位于新 LAN 子网内');

	if (start == sub.network || start == sub.broadcast || end == sub.broadcast)
		return fail('invalid_dhcp_range', 'DHCP 地址池不能包含子网地址或广播地址');

	if (start <= sub.address && sub.address <= end)
		return fail('dhcp_range_conflict', 'DHCP 地址池不能包含路由器 LAN 地址');

	let limit = end - start + 1;

	if (limit > 4096)
		return fail('dhcp_range_too_large', 'DHCP 地址池最多 4096 个地址');

	if (!valid_leasetime(a.leasetime))
		return fail('invalid_leasetime', 'DHCP 租期格式无效');

	for (let other in netCfg) {
		if (other == name || netCfg[other]['.type'] != 'interface')
			continue;

		for (let val in as_array(netCfg[other].ipaddr)) {
			let os = parse_cidr(val);

			if (os != null && subnet_overlap(sub, os))
				return fail('subnet_conflict', `新 LAN 子网与接口 ${other} 的地址 ${os.cidr} 重叠`, { conflict: other });
		}
	}

	for (let other in rtMap) {
		if (other == name)
			continue;

		for (let item in (rtMap[other]?.['ipv4-address'] ?? [])) {
			let os = ipv4_range_of_status(item);

			if (os != null && subnet_overlap(sub, os))
				return fail('subnet_conflict', `新 LAN 子网与接口 ${other} 的运行地址 ${os.cidr} 重叠`, { conflict: other });
		}
	}

	let oldDhcp = dhcpCfg[name] ?? null;
	let curEnabled = oldDhcp == null ? true : oldDhcp.ignore != '1';
	let newEnabled = curEnabled;

	if (a.dhcp_enabled != null && a.dhcp_enabled != '') {
		if (a.dhcp_enabled == '1' || a.dhcp_enabled == 'true' || a.dhcp_enabled === true)
			newEnabled = true;
		else if (a.dhcp_enabled == '0' || a.dhcp_enabled == 'false' || a.dhcp_enabled === false)
			newEnabled = false;
		else
			return fail('invalid_dhcp_enabled', 'DHCPv4 开关必须是 1 或 0');
	}

	let curDns = dhcp_dns_list(oldDhcp);
	let newDns = curDns;
	let dnsChanged = a.dns_changed === true || a.dns_changed == 1 || a.dns_changed == '1';

	if (dnsChanged) {
		let dres = parse_dns_input(a.dns ?? '');

		if (!dres.ok)
			return dres;

		newDns = dres.list;
	}

	let zone = trim(`${a.zone ?? ''}`);

	if (zone != '') {
		let found = false;

		for (let z in zones)
			if (z.name == zone)
				found = true;

		if (!found)
			return fail('invalid_zone', `防火墙区域 ${zone} 不存在`);
	}

	let oldZone = zoneMap[name] ?? '';
	let startOffset = start - sub.network;
	let noChange = existing != null && (existing.device ?? '') == device
		&& (cidr_of_lan(existing, existing.netmask)?.cidr ?? '') == sub.cidr
		&& (dhcp_effective(oldDhcp ?? {})).start == startOffset
		&& (dhcp_effective(oldDhcp ?? {})).limit == limit
		&& (dhcp_effective(oldDhcp ?? {})).leasetime == a.leasetime
		&& curEnabled == newEnabled && dns_array_equal(curDns, newDns) && oldZone == zone;

	return {
		ok: true,
		section: section,
		name: name,
		device: device,
		ipaddr: sub.cidr,
		dhcp_start_offset: startOffset,
		dhcp_limit: limit,
		leasetime: a.leasetime,
		dhcp_start_ip: int_to_ipv4(start),
		dhcp_end_ip: int_to_ipv4(end),
		dhcp_enabled: newEnabled,
		dhcp_dns: newDns,
		dhcp_options: dhcp_compile_options(oldDhcp, newDns),
		zone: zone,
		old_zone: oldZone,
		no_change: noChange
	};
}

function apply_zone_membership(name, targetZone) {
	let stage = 'read';

	try {
		let fw = read_config('firewall');
		let f = uci.cursor();

		if (!f.load('firewall'))
			die('无法读取 firewall 配置');

		for (let k in fw) {
			let sec = fw[k];

			if (sec['.type'] != 'zone')
				continue;

			stage = `zone ${sec.name ?? k}`;
			let has = index(as_array(sec.network), name) >= 0;

			if (sec.name == targetZone) {
				if (!has)
					f.list_append('firewall', k, 'network', name);
			}
			else if (has) {
				f.list_remove('firewall', k, 'network', name);
			}
		}

		stage = 'commit';
		if (!f.commit('firewall'))
			die('提交 firewall 配置失败');
	}
	catch (e) {
		die(`设置防火墙区域成员失败（${stage}）：${e}`);
	}
}

function apply_local_network_uci(plan, creating) {
	let c = uci.cursor();

	if (!c.load('network'))
		die('无法读取 network 配置');

	if (creating)
		c.set('network', plan.name, 'interface');

	c.set('network', plan.name, 'device', plan.device);
	c.set('network', plan.name, 'proto', 'static');
	c.set('network', plan.name, 'ipaddr', plan.ipaddr);
	c.delete('network', plan.name, 'netmask');
	c.delete('network', plan.name, 'gateway');

	if (!c.commit('network'))
		die('提交 network 配置失败');

	let d = uci.cursor();

	if (!d.load('dhcp'))
		die('无法读取 dhcp 配置');

	if (d.get_all('dhcp', plan.name) == null) {
		d.set('dhcp', plan.name, 'dhcp');
		d.set('dhcp', plan.name, 'interface', plan.name);
		d.set('dhcp', plan.name, 'dhcpv4', 'server');
		d.set('dhcp', plan.name, 'ra', 'disabled');
	}

	d.set('dhcp', plan.name, 'interface', plan.name);
	d.set('dhcp', plan.name, 'start', plan.dhcp_start_offset);
	d.set('dhcp', plan.name, 'limit', plan.dhcp_limit);
	d.set('dhcp', plan.name, 'leasetime', plan.leasetime);

	if (plan.dhcp_enabled)
		d.delete('dhcp', plan.name, 'ignore');
	else
		d.set('dhcp', plan.name, 'ignore', '1');

	d.delete('dhcp', plan.name, 'dhcp_option');

	for (let opt in plan.dhcp_options)
		d.list_append('dhcp', plan.name, 'dhcp_option', opt);

	if (!d.commit('dhcp'))
		die('提交 dhcp 配置失败');

	apply_zone_membership(plan.name, plan.zone);
}

function firewall_runtime_up() {
	let out = run_cmd("nft list tables 2>/dev/null | grep -q 'inet fw4' && echo nm_fw4_up");
	return index(out, 'nm_fw4_up') >= 0;
}

function validate_zone_change(a, netCfg, fwCfg, section) {
	let existing = section != '' ? fwCfg[section] : null;

	if (section != '' && (!existing || existing['.type'] != 'zone'))
		return fail('zone_not_found', '防火墙区域不存在');

	let name = existing != null ? (existing.name ?? '') : trim(`${a.name ?? ''}`);

	if (existing != null && a.name != null && a.name != '' && a.name != name)
		return fail('zone_rename_not_supported', '不支持修改已有防火墙区域名称');

	if (name == '' || match(name, /^[A-Za-z0-9_][A-Za-z0-9_.-]{0,15}$/) == null)
		return fail('invalid_zone_name', '区域名称须为 1–16 个字母/数字/点/横线/下划线');

	for (let k in fwCfg)
		if (k != section && fwCfg[k]['.type'] == 'zone' && fwCfg[k].name == name)
			return fail('zone_name_exists', `防火墙区域 ${name} 已存在`);

	let input = (a.input ?? '');
	let output = (a.output ?? '');
	let forward = (a.forward ?? '');

	for (let p in [ input, output, forward ])
		if (p != 'ACCEPT' && p != 'REJECT' && p != 'DROP')
			return fail('invalid_zone_policy', '区域策略必须是 ACCEPT / REJECT / DROP');

	let networks = parse_name_list(a.networks ?? '');

	for (let n in networks) {
		if (netCfg[n] == null || netCfg[n]['.type'] != 'interface')
			return fail('zone_network_missing', `接口 ${n} 不存在`, { network: n });

		for (let k in fwCfg) {
			if (k == section || fwCfg[k]['.type'] != 'zone')
				continue;

			if (index(as_array(fwCfg[k].network), n) >= 0)
				return fail('network_in_other_zone', `接口 ${n} 已属于区域 ${fwCfg[k].name}`, { network: n, zone: fwCfg[k].name });
		}
	}

	let allowWan = a.allow_wan == '1' || a.allow_wan === true || a.allow_wan == 'true';
	let masq = a.masq == '1' || a.masq === true || a.masq == 'true';
	let mtuFix = a.mtu_fix == '1' || a.mtu_fix === true || a.mtu_fix == 'true';

	if (name == 'wan')
		allowWan = true;

	let noChange = existing != null && join('\n', as_array(existing.network)) == join('\n', networks)
		&& (existing.input ?? 'REJECT') == input && (existing.output ?? 'ACCEPT') == output
		&& (existing.forward ?? 'REJECT') == forward
		&& (existing.masq == '1' || existing.masq === true) == masq
		&& (existing.mtu_fix == '1' || existing.mtu_fix === true) == mtuFix;

	if (existing != null) {
		let hasForward = false;

		for (let k in fwCfg)
			if (fwCfg[k]['.type'] == 'forwarding' && fwCfg[k].src == name && fwCfg[k].dest == 'wan')
				hasForward = true;

		if (hasForward != allowWan)
			noChange = false;
	}

	return {
		ok: true, section: section, name: name, networks: networks,
		input: input, output: output, forward: forward,
		allow_wan: allowWan, masq: masq, mtu_fix: mtuFix,
		no_change: noChange
	};
}

function apply_firewall_zone(plan, fwCfg, creating) {
	let fc = uci.cursor();

	if (!fc.load('firewall'))
		die('无法读取 firewall 配置');

	let sid = plan.section;
	let newForward = null;

	if (creating) {
		let seq = 0;
		sid = null;
		while (sid == null) {
			let cand = sprintf('nmzone_%d_%d', time(), ++seq);
			if (fc.get_all('firewall', cand) == null) sid = cand;
		}
		fc.set('firewall', sid, 'zone');
	}

	fc.set('firewall', sid, 'name', plan.name);
	fc.set('firewall', sid, 'input', plan.input);
	fc.set('firewall', sid, 'output', plan.output);
	fc.set('firewall', sid, 'forward', plan.forward);
	fc.delete('firewall', sid, 'network');
	for (let n in plan.networks)
		fc.list_append('firewall', sid, 'network', n);
	if (plan.masq) fc.set('firewall', sid, 'masq', '1'); else fc.delete('firewall', sid, 'masq');
	if (plan.mtu_fix) fc.set('firewall', sid, 'mtu_fix', '1'); else fc.delete('firewall', sid, 'mtu_fix');

	if (plan.name != 'wan') {
		let found = false;

		for (let k in fwCfg) {
			if (fwCfg[k]['.type'] != 'forwarding' || fwCfg[k].src != plan.name || fwCfg[k].dest != 'wan')
				continue;

			found = true;

			if (!plan.allow_wan && k != newForward)
				fc.delete('firewall', k);
		}

		if (plan.allow_wan && !found) {
			let seq = 0;
			newForward = null;
			while (newForward == null) {
				let cand = sprintf('nmforward_%d_%d', time(), ++seq);
				if (fc.get_all('firewall', cand) == null) newForward = cand;
			}
			fc.set('firewall', newForward, 'forwarding');
			fc.set('firewall', newForward, 'src', plan.name);
			fc.set('firewall', newForward, 'dest', 'wan');
		}
	}

	if (!fc.commit('firewall'))
		die('提交 firewall 配置失败');
}

function make_zone_lookup(fwCfg) {
	let names = {};

	for (let k in fwCfg)
		if (fwCfg[k]['.type'] == 'zone' && type(fwCfg[k].name) == 'string')
			names[fwCfg[k].name] = k;

	return names;
}

function port_spec_valid(s) {
	let parts = split(`${s ?? ''}`, '-');

	if (length(parts) == 1) {
		let n = parts[0];
		return match(n, /^[0-9]{1,5}$/) != null && int(n) >= 1 && int(n) <= 65535;
	}

	if (length(parts) == 2) {
		for (let p in parts)
			if (match(p, /^[0-9]{1,5}$/) == null || int(p) < 1 || int(p) > 65535)
				return false;
		return int(parts[0]) <= int(parts[1]);
	}

	return false;
}

function validate_redirect_change(a, netCfg, fwCfg, section) {
	let existing = section != '' ? fwCfg[section] : null;

	if (section != '' && (!existing || existing['.type'] != 'redirect' || section == 'nm_dmz'))
		return fail('redirect_not_found', '端口转发规则不存在');

	let zones = make_zone_lookup(fwCfg);

	if (zones.wan == null || zones.lan == null)
		return fail('unsupported', '需要同时存在 wan 和 lan 防火墙区域');

	let name = trim(`${a.name ?? ''}`);

	if (name == '' || length(name) > 64)
		return fail('invalid_redirect_name', '规则名称不能为空且不超过 64 字节');

	for (let i = 0; i < length(name); i++) {
		let c = ord(name, i);
		if (c < 32 || c == 127)
			return fail('invalid_redirect_name', '规则名称不能包含控制字符');
	}

	let proto = `${a.proto ?? 'tcp'}`;

	if (proto == 'both') proto = 'tcp udp';

	if (proto != 'tcp' && proto != 'udp' && proto != 'tcp udp')
		return fail('invalid_redirect_proto', '协议必须是 tcp、udp 或两者');

	let ext = `${a.ext_port ?? ''}`;
	let destPort = `${a.dest_port ?? ''}`;

	if (!port_spec_valid(ext))
		return fail('invalid_external_port', '外部端口必须是 1–65535 的单端口或起止范围');

	if (destPort == '')
		destPort = ext;

	if (!port_spec_valid(destPort))
		return fail('invalid_dest_port', '内部端口必须是 1–65535 的单端口或起止范围');

	let ip = ipv4_to_int(a.dest_ip ?? '');
	let lan = netCfg.lan;
	let sub = lan ? cidr_of_lan(lan, lan.netmask) : null;

	if (ip == null || sub == null || (ip & sub.mask) != sub.network
		|| ip == sub.network || ip == sub.broadcast || ip == sub.address)
		return fail('invalid_dest_ip', '内部 IP 必须是 LAN 子网内的一个主机地址');

	let enabled = a.enabled == '1' || a.enabled === true || a.enabled == 'true';

	let noChange = existing != null && (existing.name ?? '') == name && (existing.proto ?? 'tcp') == proto
		&& (existing.src_dport ?? '') == ext && (existing.dest_port ?? '') == destPort
		&& (existing.dest_ip ?? '') == int_to_ipv4(ip) && (existing.enabled != '0') == enabled;

	return {
		ok: true, section: section, name: name, proto: proto, ext_port: ext,
		dest_port: destPort, dest_ip: int_to_ipv4(ip), enabled: enabled, no_change: noChange
	};
}

function apply_redirect(plan, creating) {
	let c = uci.cursor();
	if (!c.load('firewall')) die('无法读取 firewall 配置');

	let sid = plan.section;

	if (creating) {
		let seq = 0;
		sid = null;
		while (sid == null) {
			let cand = sprintf('nmport_%d_%d', time(), ++seq);
			if (c.get_all('firewall', cand) == null) sid = cand;
		}
		c.set('firewall', sid, 'redirect');
	}

	c.set('firewall', sid, 'name', plan.name);
	c.set('firewall', sid, 'src', 'wan');
	c.set('firewall', sid, 'dest', 'lan');
	c.set('firewall', sid, 'target', 'DNAT');
	c.set('firewall', sid, 'proto', plan.proto);
	c.set('firewall', sid, 'src_dport', plan.ext_port);
	c.set('firewall', sid, 'dest_port', plan.dest_port);
	c.set('firewall', sid, 'dest_ip', plan.dest_ip);
	if (plan.enabled) c.delete('firewall', sid, 'enabled'); else c.set('firewall', sid, 'enabled', '0');

	if (!c.commit('firewall')) die('提交 firewall 配置失败');
	return sid;
}

function validate_dmz_change(a, netCfg) {
	let enabled = a.enabled == '1' || a.enabled === true || a.enabled == 'true';
	let ip = enabled ? ipv4_to_int(a.dest_ip ?? '') : null;
	let lan = netCfg.lan;
	let sub = lan ? cidr_of_lan(lan, lan.netmask) : null;

	if (enabled) {
		if (ip == null || sub == null || (ip & sub.mask) != sub.network
			|| ip == sub.network || ip == sub.broadcast || ip == sub.address)
			return fail('invalid_dmz_ip', 'DMZ 主机必须是 LAN 子网内的一个主机地址');
	}

	return { ok: true, enabled: enabled, dest_ip: enabled ? int_to_ipv4(ip) : '' };
}

function apply_dmz(plan, current) {
	let c = uci.cursor();
	if (!c.load('firewall')) die('无法读取 firewall 配置');

	if (plan.enabled) {
		c.set('firewall', 'nm_dmz', 'redirect');
		c.set('firewall', 'nm_dmz', 'name', 'DMZ (Network Manager)');
		c.set('firewall', 'nm_dmz', 'src', 'wan');
		c.set('firewall', 'nm_dmz', 'dest', 'lan');
		c.set('firewall', 'nm_dmz', 'target', 'DNAT');
		c.set('firewall', 'nm_dmz', 'proto', 'all');
		c.set('firewall', 'nm_dmz', 'family', 'ipv4');
		c.set('firewall', 'nm_dmz', 'dest_ip', plan.dest_ip);
		c.delete('firewall', 'nm_dmz', 'enabled');
	}
	else if (current != null) {
		c.delete('firewall', 'nm_dmz');
	}

	if (!c.commit('firewall')) die('提交 firewall 配置失败');
}

function validate_dns_change(a, dhcpCfg, dohCfg) {
	let mode = trim(`${a.mode ?? ''}`);

	if (mode != 'auto' && mode != 'custom' && mode != 'doh')
		return fail('invalid_dns_mode', 'DNS 模式必须是 auto、custom 或 doh');

	let state = get_dns_state(dhcpCfg, dohCfg);
	let servers = [];
	let url = '';
	let bootstrap = '';

	if (mode == 'custom') {
		let r = parse_dns_input(a.servers ?? '');

		if (!r.ok)
			return fail('invalid_dns_servers', '自定义上游 DNS 必须是合法 IPv4 地址，多个用逗号/空格分隔');

		servers = r.list;

		if (length(servers) == 0)
			return fail('invalid_dns_servers', '至少填写一个自定义上游 DNS');
	}

	if (mode == 'doh') {
		if (!state.doh_available)
			return fail('doh_unavailable', '未安装 https-dns-proxy，无法启用 DoH；请先从软件源安装该包');

		url = trim(`${a.doh_url ?? ''}`);
		if (length(url) > 200 || index(url, 'https://') != 0 || match(url, /[[:space:]"'<>]/) != null)
			return fail('invalid_doh_url', 'DoH URL 必须以 https:// 开头，且不能包含空格或引号');

		let braw = trim(`${a.doh_bootstrap ?? ''}`);
		if (braw == '') braw = '1.1.1.1,1.0.0.1';
		let br = parse_dns_input(braw);
		if (!br.ok || length(br.list) == 0)
			return fail('invalid_doh_bootstrap', 'DoH bootstrap DNS 必须是合法 IPv4 地址，多个用逗号/空格分隔');
		bootstrap = join(',', br.list);
	}

	let noChange = state.mode == mode;

	if (noChange && mode == 'custom')
		noChange = dns_array_equal(state.servers, servers);

	if (noChange && mode == 'doh')
		noChange = state.doh.url == url && state.doh.bootstrap == bootstrap;

	return {
		ok: true, mode: mode, servers: servers, doh_url: url, doh_bootstrap: bootstrap,
		no_change: noChange
	};
}

function apply_dns_choice(plan) {
	if (plan.mode == 'doh') {
		run_cmd('/etc/init.d/https-dns-proxy stop >/dev/null 2>&1');
		fs.writefile(DOH_FILE, build_doh_config(plan.doh_url, plan.doh_bootstrap));
		run_cmd('/etc/init.d/https-dns-proxy enable >/dev/null 2>&1');
		run_cmd('/etc/init.d/https-dns-proxy restart >/dev/null 2>&1');
		run_cmd('sleep 1');
		return;
	}

	run_cmd('/etc/init.d/https-dns-proxy stop >/dev/null 2>&1');
	run_cmd('/etc/init.d/https-dns-proxy disable >/dev/null 2>&1');

	if (exists(DOH_FILE)) {
		let dc = uci.cursor();
		if (dc.load('https-dns-proxy')) {
			if (dc.get_all('https-dns-proxy', 'config') != null)
				dc.set('https-dns-proxy', 'config', 'nm_enabled', '0');
			dc.commit('https-dns-proxy');
		}
	}

	let before = read_config('dhcp');
	let dk = dnsmasq_section(before);
	if (dk == null) die('找不到 dnsmasq 配置节');
	let c = uci.cursor();
	if (!c.load('dhcp')) die('无法读取 dhcp 配置');
	c.delete('dhcp', dk, 'server');
	c.delete('dhcp', dk, 'noresolv');
	c.delete('dhcp', dk, 'doh_backup_server');
	c.delete('dhcp', dk, 'doh_backup_noresolv');

	if (plan.mode == 'custom') {
		c.set('dhcp', dk, 'noresolv', '1');
		for (let srv in plan.servers)
			c.list_append('dhcp', dk, 'server', srv);
	}

	if (!c.commit('dhcp')) die('提交 dhcp 配置失败');
}

function port_role_plan(a, netCfg, fwCfg, port, targetRole, zoneMap) {
	if (targetRole != 'lan' && targetRole != 'wan' && targetRole != 'unassigned')
		return fail('invalid_port_role', '端口角色必须是 lan、wan 或 unassigned');

	if (port == '' || match(port, /^[a-zA-Z0-9_.-]+$/) == null)
		return fail('invalid_port', '端口名称无效');

	let ownerIfaces = [];
	let bridgesWith = [];
	let lane = as_array(netCfg[LAN]?.device ?? '')[0] ?? null;

	for (let k in netCfg) {
		let sec = netCfg[k];

		if (sec['.type'] == 'interface' && (sec.device ?? '') == port)
			push(ownerIfaces, { name: k, cfg: sec });

		if (sec['.type'] == 'device' && sec.type == 'bridge' && index(as_array(sec.ports), port) >= 0)
			push(bridgesWith, { section: k, cfg: sec });
	}

	if (length(ownerIfaces) == 0 && length(bridgesWith) == 0 && fs.stat('/sys/class/net/' + port) == null)
		return fail('port_not_found', `找不到物理端口 ${port}`);

	let curRole = 'unassigned';

	for (let oi in ownerIfaces) {
		let z = zoneMap[oi.name] ?? '';
		if (z == 'wan') curRole = 'wan';
		else if (z == 'lan') curRole = 'lan';
		else if (curRole == 'unassigned') curRole = 'other';
	}

	for (let b in bridgesWith) {
		for (let ni in netCfg) {
			if (netCfg[ni]['.type'] == 'interface' && (netCfg[ni].device ?? '') == b.cfg.name) {
				let z = zoneMap[ni] ?? '';
				if (z == 'wan') curRole = 'wan';
				else if (z == 'lan') curRole = 'lan';
				else if (curRole == 'unassigned') curRole = 'other';
			}
		}
	}

	if (curRole == targetRole)
		return { ok: true, no_change: true, port: port, role: targetRole };

	let deleteIfaces = [];
	for (let oi in ownerIfaces) {
		if (oi.cfg.nm_auto_role == '1')
			push(deleteIfaces, oi.name);
		else
			return fail('port_used_by_interface', `端口 ${port} 被接口 ${oi.name} 直接使用，不能直接切换角色`, { owner: oi.name });
	}

	for (let b in bridgesWith) {
		if (length(as_array(b.cfg.ports)) <= 1)
			return fail('last_bridge_port', `端口 ${port} 是网桥 ${b.cfg.name ?? b.section} 的最后一个配置端口`, { bridge: b.cfg.name ?? b.section });
	}

	let targetBridge = null;
	let lanBridgeName = lane;

	if (targetRole == 'lan') {
		for (let k in netCfg) {
			let sec = netCfg[k];
			if (sec['.type'] == 'device' && sec.type == 'bridge' && sec.name == lane) {
				targetBridge = { section: k, cfg: sec };
				break;
			}
		}
		if (targetBridge == null)
			return fail('lan_bridge_missing', '找不到主网络使用的网桥设备');
	}

	let createIface = null;
	let wanZoneSec = null;

	if (targetRole == 'wan') {
		for (let k in fwCfg)
			if (fwCfg[k]['.type'] == 'zone' && fwCfg[k].name == 'wan')
				wanZoneSec = k;

		if (wanZoneSec == null)
			return fail('wan_zone_missing', '找不到 wan 防火墙区域');

		createIface = `nmw_${port}`;

		if (netCfg[createIface] != null)
			return fail('interface_name_conflict', `自动 WAN 接口名 ${createIface} 已存在`, { name: createIface });
	}

	return {
		ok: true, no_change: false, port: port, role: targetRole,
		remove_bridges: bridgesWith, add_bridge: targetBridge,
		delete_ifaces: deleteIfaces, create_iface: createIface,
		lan_bridge_name: lanBridgeName
	};
}

function apply_port_role(plan) {
	let c = uci.cursor();
	if (!c.load('network')) die('无法读取 network 配置');

	for (let b in plan.remove_bridges)
		c.list_remove('network', b.section, 'ports', plan.port);

	if (plan.add_bridge != null)
		c.list_append('network', plan.add_bridge.section, 'ports', plan.port);

	for (let n in plan.delete_ifaces)
		c.delete('network', n);

	if (plan.create_iface != null) {
		c.set('network', plan.create_iface, 'interface');
		c.set('network', plan.create_iface, 'proto', 'dhcp');
		c.set('network', plan.create_iface, 'device', plan.port);
		c.set('network', plan.create_iface, 'nm_auto_role', '1');
		c.set('network', plan.create_iface, 'metric', '30');
	}

	if (!c.commit('network')) die('提交 network 配置失败');

	if (length(plan.delete_ifaces) > 0 || plan.create_iface != null) {
		let fwCfg = read_config('firewall');
		let f = uci.cursor();
		if (!f.load('firewall')) die('无法读取 firewall 配置');

		for (let k in fwCfg) {
			let sec = fwCfg[k];
			if (sec['.type'] != 'zone') continue;

			let changed = false;
			for (let n in plan.delete_ifaces) {
				if (index(as_array(sec.network), n) >= 0) {
					f.list_remove('firewall', k, 'network', n);
					changed = true;
				}
			}

			if (plan.create_iface != null && sec.name == 'wan' && index(as_array(sec.network), plan.create_iface) < 0) {
				f.list_append('firewall', k, 'network', plan.create_iface);
				changed = true;
			}

			if (changed && !f.commit('firewall')) die('提交 firewall 配置失败');
		}
	}
}

function validate_vlan_change(a, netCfg, section) {
	let existing = section != '' ? netCfg[section] : null;

	if (section != '' && (!existing || existing['.type'] != 'device' || existing.type != '8021q'))
		return fail('vlan_not_found', 'VLAN 子接口不存在');

	let name = existing != null ? (existing.name ?? '') : trim(`${a.name ?? ''}`);

	if (existing != null && a.name != null && a.name != '' && a.name != name)
		return fail('vlan_rename_not_supported', 'VLAN 子接口名称创建后不可修改');

	if (match(name, /^[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}$/) == null)
		return fail('invalid_vlan_name', 'VLAN 设备名须为 1–15 个字母/数字/点/横线/下划线');

	for (let k in netCfg)
		if (k != section && (netCfg[k]['name'] ?? k) == name)
			return fail('vlan_name_exists', `设备或接口名 ${name} 已存在`);

	let ifname = trim(`${a.ifname ?? ''}`);
	if (ifname == '' || ifname == 'eth0' || ifname == 'lo')
		return fail('invalid_vlan_port', '请选择底层物理端口');

	let devData = ubus_json('network.device status') ?? {};
	let d = devData[ifname];
	if (d == null) {
		if (fs.stat('/sys/class/net/' + ifname) == null)
			return fail('invalid_vlan_port', `端口 ${ifname} 不是可用的物理/以太端口`);
	}
	else if (d.devtype != 'dsa' && d.devtype != 'ethernet') {
		return fail('invalid_vlan_port', `端口 ${ifname} 不是可用的物理/以太端口`);
	}

	for (let k in netCfg) {
		let sec = netCfg[k];
		if (sec['.type'] == 'device' && sec.type == 'bridge' && index(as_array(sec.ports), ifname) >= 0)
			return fail('port_in_bridge', `端口 ${ifname} 仍属于网桥 ${sec.name ?? k}；请先把端口角色设为未分配`);
		if (sec['.type'] == 'interface' && (sec.device ?? '') == ifname)
			return fail('port_used_by_interface', `端口 ${ifname} 被接口 ${k} 直接使用`);
	}

	let vidStr = trim(`${a.vid ?? ''}`);
	if (match(vidStr, /^[0-9]{1,4}$/) == null || int(vidStr) < 1 || int(vidStr) > 4094)
		return fail('invalid_vid', 'VLAN ID 必须是 1–4094 的整数');

	let vid = int(vidStr);
	let noChange = existing != null && (existing.ifname ?? '') == ifname && (existing.vid != null && int(existing.vid) == vid);

	return { ok: true, section: section, name: name, ifname: ifname, vid: vid, no_change: noChange };
}

function apply_vlan(plan, creating) {
	let c = uci.cursor();
	if (!c.load('network')) die('无法读取 network 配置');
	let sid = plan.section;

	if (creating) {
		let seq = 0;
		sid = null;
		while (sid == null) {
			let cand = sprintf('nmvlan_%d_%d', time(), ++seq);
			if (c.get_all('network', cand) == null) sid = cand;
		}
		c.set('network', sid, 'device');
	}

	c.set('network', sid, 'type', '8021q');
	c.set('network', sid, 'name', plan.name);
	c.set('network', sid, 'ifname', plan.ifname);
	c.set('network', sid, 'vid', `${plan.vid}`);

	if (!c.commit('network')) die('提交 network 配置失败');
}

const methods = {
	/* Cheap status / pending confirmation summary (for page banner polling). */
	status: {
		args: {},
		call: function(req) {
			req.reply({
				ok: true,
				revision: config_revision(),
				task: pending_summary()
			});
			return null;
		}
	},

	/* Read-only network overview. No secrets are returned. */
	overview: {
		args: {},
		call: function(req) {
			try {
				req.reply(build_overview());
			}
			catch (e) {
				req.reply(fail('overview_failed', `${e}`));
			}
			return null;
		}
	},

	/* Edit the main LAN IPv4 address / DHCP pool / lease.
	 * The change is applied with a durable trial: old LAN IP is kept as a
	 * temporary alias until confirm; timeout/reboot restores the snapshot. */
	update_lan: {
		args: {
			base_revision: '',
			ipaddr: '',
			dhcp_start: '',
			dhcp_end: '',
			leasetime: '',
			dhcp_enabled: '',
			dns: '',
			dns_changed: false,
			timeout: 0
		},
		call: function(req) {
			let a = req.args;
			let task = pending_summary();

			if (task != null) {
				req.reply(fail('busy', '已有网络配置任务正在执行', { task: task }));
				return null;
			}

			let rev = config_revision();

			if (a.base_revision != rev) {
				req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev }));
				return null;
			}

			let netCfg = read_config('network');
			let dhcpCfg = read_config('dhcp');
			let rt = runtime_interfaces();
			let plan = validate_lan_change(netCfg, dhcpCfg, a, rt.map);

			if (!plan.ok) {
				req.reply(plan);
				return null;
			}

			let current = plan.current;
			let wanted = plan.address;
			let currentDhcp = dhcp_effective(dhcpCfg[LAN] ?? null);
			let oldDhcpSec = dhcpCfg[LAN] ?? null;
			let curEnabled = oldDhcpSec?.ignore != '1';
			let newEnabled = curEnabled;

			if (a.dhcp_enabled != null && a.dhcp_enabled != '') {
				if (a.dhcp_enabled == '1' || a.dhcp_enabled == 'true' || a.dhcp_enabled === true)
					newEnabled = true;
				else if (a.dhcp_enabled == '0' || a.dhcp_enabled == 'false' || a.dhcp_enabled === false)
					newEnabled = false;
				else {
					req.reply(fail('invalid_dhcp_enabled', 'DHCPv4 开关必须是 1 或 0'));
					return null;
				}
			}

			let dnsChanged = a.dns_changed === true || a.dns_changed == 1 || a.dns_changed == '1';
			let curDns = dhcp_dns_list(oldDhcpSec);
			let newDns = curDns;

			if (dnsChanged) {
				let dres = parse_dns_input(a.dns ?? '');

				if (!dres.ok) {
					req.reply(dres);
					return null;
				}

				newDns = dres.list;
			}

			plan.dhcp_enabled = newEnabled;
			plan.dhcp_dns = newDns;
			plan.dhcp_options = dhcp_compile_options(oldDhcpSec, newDns);

			if (current.cidr == plan.ipaddr && currentDhcp.start == plan.dhcp_start_offset
				&& currentDhcp.limit == plan.dhcp_limit && currentDhcp.leasetime == plan.leasetime
				&& curEnabled == newEnabled && dns_array_equal(curDns, newDns)) {
				req.reply(fail('no_change', '配置没有变化'));
				return null;
			}

			let rawNetwork = read_text(NETWORK_FILE);
			let rawDhcp = read_text(DHCP_FILE);

			if (rawNetwork == null || rawDhcp == null) {
				req.reply(fail('config_unreadable', '无法读取 network/dhcp 配置'));
				return null;
			}

			let timeout = timeout_from_arg(a.timeout);
			let id = sprintf('%d', time());
			let tmpDir = STATE_DIR + '/.pending.new';
			let changedIp = wanted.cidr != current.cidr;
			let deadline = time() + timeout;

			try {
				run_cmd('rm -rf ' + shell_quote(tmpDir) + ' && mkdir -p ' + shell_quote(tmpDir) + ' && chmod 700 ' + shell_quote(STATE_DIR) + ' ' + shell_quote(tmpDir));
				fs.writefile(tmpDir + '/before.network', rawNetwork);
				fs.writefile(tmpDir + '/before.dhcp', rawDhcp);
				fs.writefile(tmpDir + '/id', id);

				apply_lan_uci(plan);

				let finalNetwork = read_text(NETWORK_FILE);
				let finalDhcp = read_text(DHCP_FILE);

				if (finalNetwork == null || finalDhcp == null)
					die('无法保存修改后的最终快照');

				fs.writefile(tmpDir + '/final.network', finalNetwork);
				fs.writefile(tmpDir + '/final.dhcp', finalDhcp);

				if (changedIp)
					add_lan_alias(current.cidr);

				let expectedNetwork = read_text(NETWORK_FILE);
				let expectedFirewall = read_text(FIREWALL_FILE);
				if (expectedNetwork == null)
					die('无法读取验证后的 network 配置');
				fs.writefile(tmpDir + '/expected.network', expectedNetwork);
				fs.writefile(tmpDir + '/expected.dhcp', finalDhcp);
				if (expectedFirewall != null)
					fs.writefile(tmpDir + '/expected.firewall', expectedFirewall);
				fs.writefile(tmpDir + '/state', 'pending');
				fs.writefile(tmpDir + '/deadline', sprintf('%d', deadline));
				fs.writefile(tmpDir + '/timeout', sprintf('%d', timeout));
				fs.writefile(tmpDir + '/kind', 'lan');
				fs.writefile(tmpDir + '/target', LAN);
				fs.writefile(tmpDir + '/needs_final', changedIp ? '1' : '0');
				fs.writefile(tmpDir + '/old_host', int_to_ipv4(current.address));
				fs.writefile(tmpDir + '/new_host', int_to_ipv4(wanted.address));
				fs.writefile(tmpDir + '/old_cidr', current.cidr);
				fs.writefile(tmpDir + '/new_cidr', wanted.cidr);

				if (exists(PENDING_DIR))
					die('已有的待确认事务目录未清理');

				if (!fs.rename(tmpDir, PENDING_DIR))
					die('无法保存待确认事务');

				start_wait_script(id);
				reload_network_and_dhcp();

				let verified = verify_lan_runtime(wanted);

				if (!verified) {
					let rb = run_txn_helper('rollback', id);
					req.reply(fail('apply_failed', 'LAN 运行状态验证失败，已回滚到修改前配置', {
						rolled_back: index(rb, 'OK') >= 0,
						revision: config_revision(),
						expected: plan.ipaddr
					}));
					return null;
				}

				let still = pending_summary();

				if (still == null || still.id != id || still.phase != 'pending_confirm') {
					req.reply(fail('apply_failed', '试用期在验证期间已结束，配置已自动回滚',
						{ rolled_back: true, revision: config_revision() }));
					return null;
				}

				req.reply({
					ok: true,
					status: 'pending_confirm',
					task: id,
					timeout: timeout,
					deadline: deadline,
					needs_final: changedIp,
					old_host: int_to_ipv4(current.address),
					new_host: int_to_ipv4(wanted.address),
					old_cidr: current.cidr,
					new_cidr: plan.ipaddr,
					dhcp: {
						start: plan.dhcp_start_ip,
						end: plan.dhcp_end_ip,
						leasetime: plan.leasetime
					},
					revision: config_revision()
				});
			}
			catch (e) {
				run_cmd('rm -rf ' + shell_quote(tmpDir));
				restore_own_files(rawNetwork, rawDhcp);

				if (exists(PENDING_DIR))
					run_cmd('rm -rf ' + shell_quote(PENDING_DIR));

				req.reply(fail('apply_failed', `应用 LAN 配置失败并已恢复：${e}`,
					{ rolled_back: true, revision: config_revision() }));
			}

			return null;
		}
	},

	/* Edit one existing WAN interface: DHCP / static IPv4 / PPPoE.
	 * Uses the same durable commit-confirm transaction as LAN, but does not
	 * create a LAN alias. A failed PPPoE auth or lost uplink can be rolled
	 * back; the local LAN management address is untouched. */
	update_wan: {
		args: {
			name: '',
			base_revision: '',
			proto: '',
			ipaddr: '',
			gateway: '',
			dns: '',
			username: '',
			password: '',
			timeout: 0
		},
		call: function(req) {
			let a = req.args;
			let task = pending_summary();

			if (task != null) {
				req.reply(fail('busy', '已有网络配置任务正在执行', { task: task }));
				return null;
			}

			let rev = config_revision();

			if (a.base_revision != rev) {
				req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev }));
				return null;
			}

			let netCfg = read_config('network');
			let fwCfg = read_config('firewall');
			let zones = zone_of_network(fwCfg);
			let rt = runtime_interfaces();
			let plan = validate_wan_change(netCfg, a, rt.map, zones);

			if (!plan.ok) {
				req.reply(plan);
				return null;
			}

			if (plan.no_change) {
				req.reply(fail('no_change', '配置没有变化'));
				return null;
			}

			let rawNetwork = read_text(NETWORK_FILE);
			let rawDhcp = read_text(DHCP_FILE);

			if (rawNetwork == null || rawDhcp == null) {
				req.reply(fail('config_unreadable', '无法读取 network/dhcp 配置'));
				return null;
			}

			let timeout = timeout_from_arg(a.timeout);
			let id = sprintf('%d', time());
			let tmpDir = STATE_DIR + '/.pending.new';
			let deadline = time() + timeout;

			try {
				run_cmd('rm -rf ' + shell_quote(tmpDir) + ' && mkdir -p ' + shell_quote(tmpDir) + ' && chmod 700 ' + shell_quote(STATE_DIR) + ' ' + shell_quote(tmpDir));
				fs.writefile(tmpDir + '/before.network', rawNetwork);
				fs.writefile(tmpDir + '/before.dhcp', rawDhcp);
				fs.writefile(tmpDir + '/id', id);

				apply_wan_uci(plan);

				let finalNetwork = read_text(NETWORK_FILE);
				let finalDhcp = read_text(DHCP_FILE);

				if (finalNetwork == null || finalDhcp == null)
					die('无法保存修改后的最终快照');

				fs.writefile(tmpDir + '/final.network', finalNetwork);
				fs.writefile(tmpDir + '/final.dhcp', finalDhcp);
				let expectedFirewall = read_text(FIREWALL_FILE);
				fs.writefile(tmpDir + '/expected.network', finalNetwork);
				fs.writefile(tmpDir + '/expected.dhcp', finalDhcp);
				if (expectedFirewall != null) fs.writefile(tmpDir + '/expected.firewall', expectedFirewall);
				fs.writefile(tmpDir + '/state', 'pending');
				fs.writefile(tmpDir + '/deadline', sprintf('%d', deadline));
				fs.writefile(tmpDir + '/timeout', sprintf('%d', timeout));
				fs.writefile(tmpDir + '/kind', 'wan');
				fs.writefile(tmpDir + '/target', plan.name);
				fs.writefile(tmpDir + '/needs_final', '0');

				if (exists(PENDING_DIR))
					die('已有的待确认事务目录未清理');

				if (!fs.rename(tmpDir, PENDING_DIR))
					die('无法保存待确认事务');

				start_wait_script(id);
				reload_network_and_dhcp();

				let verified = verify_wan_runtime(plan.name, plan.proto);

				if (!verified) {
					let rb = run_txn_helper('rollback', id);
					req.reply(fail('apply_failed', 'WAN 运行状态验证失败，已回滚到修改前配置', {
						rolled_back: index(rb, 'OK') >= 0,
						revision: config_revision(),
						expected_proto: plan.proto
					}));
					return null;
				}

				let still = pending_summary();

				if (still == null || still.id != id || still.phase != 'pending_confirm') {
					req.reply(fail('apply_failed', '试用期在验证期间已结束，配置已自动回滚',
						{ rolled_back: true, revision: config_revision() }));
					return null;
				}

				req.reply({
					ok: true,
					status: 'pending_confirm',
					task: id,
					kind: 'wan',
					target: plan.name,
					proto: plan.proto,
					timeout: timeout,
					deadline: deadline,
					needs_final: false,
					revision: config_revision()
				});
			}
			catch (e) {
				run_cmd('rm -rf ' + shell_quote(tmpDir));
				restore_own_files(rawNetwork, rawDhcp);

				if (exists(PENDING_DIR))
					run_cmd('rm -rf ' + shell_quote(PENDING_DIR));

				req.reply(fail('apply_failed', `应用 WAN 配置失败并已恢复：${e}`,
					{ rolled_back: true, revision: config_revision() }));
			}

			return null;
		}
	},

	save_reservation: {
		args: { section: '', base_revision: '', name: '', mac: '', ip: '', timeout: 0 },
		call: function(req) {
			let a = req.args;
			let task = pending_summary();

			if (task != null) {
				req.reply(fail('busy', '已有网络配置任务正在执行', { task: task }));
				return null;
			}

			let rev = config_revision();

			if (a.base_revision != rev) {
				req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev }));
				return null;
			}

			let netCfg = read_config('network');
			let dhcpCfg = read_config('dhcp');
			let section = a.section ?? '';
			let plan = validate_reservation_change(a, netCfg, dhcpCfg, section);

			if (!plan.ok) {
				req.reply(plan);
				return null;
			}

			if (plan.no_change) {
				req.reply(fail('no_change', '地址预留没有变化'));
				return null;
			}

			let rawNetwork = read_text(NETWORK_FILE);
			let rawDhcp = read_text(DHCP_FILE);

			if (rawNetwork == null || rawDhcp == null) {
				req.reply(fail('config_unreadable', '无法读取 network/dhcp 配置'));
				return null;
			}

			let sid = section != '' ? section : null;

			if (sid == null) {
				let cursor = uci.cursor();
				let seq = 0;

				while (sid == null) {
					let candidate = sprintf('nmhost_%d_%d', time(), ++seq);

					if (cursor.get_all('dhcp', candidate) == null)
						sid = candidate;
				}
			}

			let finalSection = sid;

			let applyFn = function() {
				let c = uci.cursor();

				if (!c.load('dhcp'))
					die('无法读取 dhcp 配置');

				if (!c.set('dhcp', finalSection, 'host'))
					die('无法创建地址预留');

				c.set('dhcp', finalSection, 'ip', plan.ip);
				c.delete('dhcp', finalSection, 'mac');

				for (let m in plan.macs)
					c.list_append('dhcp', finalSection, 'mac', m);

				if (plan.name != '')
					c.set('dhcp', finalSection, 'name', plan.name);
				else
					c.delete('dhcp', finalSection, 'name');

				if (!c.commit('dhcp'))
					die('提交 dhcp 配置失败');
			};

			let verifyFn = function() {
				let got = read_config('dhcp')[finalSection];

				return got != null && got['.type'] == 'host' && got.ip == plan.ip
					&& dns_array_equal(as_array(got.mac), plan.macs) && (got.name ?? '') == plan.name;
			};

			return commit_dhcp_transaction(req, 'reservation', plan.ip, rawNetwork, rawDhcp, null, applyFn, verifyFn, 'DHCP 地址预留');
		}
	},

	delete_reservation: {
		args: { section: '', base_revision: '', timeout: 0 },
		call: function(req) {
			let a = req.args;
			let task = pending_summary();

			if (task != null) {
				req.reply(fail('busy', '已有网络配置任务正在执行', { task: task }));
				return null;
			}

			let rev = config_revision();

			if (a.base_revision != rev) {
				req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev }));
				return null;
			}

			let dhcpCfg = read_config('dhcp');
			let sec = dhcpCfg[a.section ?? ''];

			if (!sec || sec['.type'] != 'host') {
				req.reply(fail('reservation_not_found', '地址预留不存在'));
				return null;
			}

			let rawNetwork = read_text(NETWORK_FILE);
			let rawDhcp = read_text(DHCP_FILE);

			if (rawNetwork == null || rawDhcp == null) {
				req.reply(fail('config_unreadable', '无法读取 network/dhcp 配置'));
				return null;
			}

			let sid = a.section;
			let label = sec.ip ?? sid;

			let applyFn = function() {
				let c = uci.cursor();

				if (!c.load('dhcp'))
					die('无法读取 dhcp 配置');

				c.delete('dhcp', sid);

				if (!c.commit('dhcp'))
					die('提交 dhcp 配置失败');
			};

			let verifyFn = function() {
				return read_config('dhcp')[sid] == null;
			};

			return commit_dhcp_transaction(req, 'reservation', label, rawNetwork, rawDhcp, null, applyFn, verifyFn, 'DHCP 地址预留');
		}
	},

	save_bridge: {
		args: { section: '', base_revision: '', name: '', ports: '', stp: '', timeout: 0 },
		call: function(req) {
			let a = req.args;
			let task = pending_summary();

			if (task != null) { req.reply(fail('busy', '已有网络配置任务正在执行', { task: task })); return null; }
			let rev = config_revision();
			if (a.base_revision != rev) { req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev })); return null; }

			let netCfg = read_config('network');
			let dhcpCfg = read_config('dhcp');
			let devData = ubus_json('network.device status') ?? {};
			let plan = validate_bridge_change(a, netCfg, devData, a.section ?? '');

			if (!plan.ok) { req.reply(plan); return null; }
			if (plan.no_change) { req.reply(fail('no_change', '网桥配置没有变化')); return null; }

			let rawNetwork = read_text(NETWORK_FILE);
			let rawDhcp = read_text(DHCP_FILE);
			if (rawNetwork == null || rawDhcp == null) { req.reply(fail('config_unreadable', '无法读取 network/dhcp 配置')); return null; }

			let creating = (a.section ?? '') == '';
			let sid = a.section ?? '';

			if (creating) {
				let cursor = uci.cursor();
				let seq = 0;
				sid = null;
				while (sid == null) {
					let candidate = sprintf('nmbridge_%d_%d', time(), ++seq);
					if (cursor.get_all('network', candidate) == null) sid = candidate;
				}
			}

			let finalSection = sid;
			let planSection = a.section ?? '';
			let applyFn = function() {
				let c = uci.cursor();
				if (!c.load('network')) die('无法读取 network 配置');
				if (creating) c.set('network', finalSection, 'device');
				c.set('network', finalSection, 'type', 'bridge');
				c.set('network', finalSection, 'name', plan.name);
				c.delete('network', finalSection, 'ports');
				for (let p in plan.ports) c.list_append('network', finalSection, 'ports', p);
				if (plan.stp) c.set('network', finalSection, 'stp', '1'); else c.delete('network', finalSection, 'stp');
				if (!c.commit('network')) die('提交 network 配置失败');
			};
			let verifyFn = function() {
				let got = read_config('network')[finalSection];
				return got != null && got['.type'] == 'device' && got.type == 'bridge'
					&& got.name == plan.name && dns_array_equal(as_array(got.ports), plan.ports)
					&& ((got.stp == '1' || got.stp === true) == plan.stp);
			};

			return commit_dhcp_transaction(req, 'bridge', plan.name, rawNetwork, rawDhcp, null, applyFn, verifyFn, '网桥');
		}
	},

	delete_bridge: {
		args: { section: '', base_revision: '', timeout: 0 },
		call: function(req) {
			let a = req.args;
			let task = pending_summary();
			if (task != null) { req.reply(fail('busy', '已有网络配置任务正在执行', { task: task })); return null; }
			let rev = config_revision();
			if (a.base_revision != rev) { req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev })); return null; }

			let netCfg = read_config('network');
			let sec = netCfg[a.section ?? ''];
			if (!sec || sec['.type'] != 'device' || sec.type != 'bridge') { req.reply(fail('bridge_not_found', '网桥不存在')); return null; }

			let users = [];
			for (let k in netCfg)
				if (netCfg[k]['.type'] == 'interface' && (netCfg[k].device ?? '') == sec.name)
					push(users, k);
			if (length(users) > 0) {
				req.reply(fail('bridge_in_use', `网桥 ${sec.name} 正被接口 ${join(', ', users)} 使用`, { users: users }));
				return null;
			}

			let rawNetwork = read_text(NETWORK_FILE);
			let rawDhcp = read_text(DHCP_FILE);
			if (rawNetwork == null || rawDhcp == null) { req.reply(fail('config_unreadable', '无法读取 network/dhcp 配置')); return null; }
			let sid = a.section;
			let applyFn = function() {
				let c = uci.cursor();
				if (!c.load('network')) die('无法读取 network 配置');
				c.delete('network', sid);
				if (!c.commit('network')) die('提交 network 配置失败');
			};
			let verifyFn = function() { return read_config('network')[sid] == null; };
			return commit_dhcp_transaction(req, 'bridge', sec.name ?? sid, rawNetwork, rawDhcp, null, applyFn, verifyFn, '网桥');
		}
	},

	save_local_network: {
		args: {
			section: '', base_revision: '', name: '', device: '', ipaddr: '',
			dhcp_start: '', dhcp_end: '', leasetime: '', dhcp_enabled: '', dns: '',
			dns_changed: false, zone: '', timeout: 0
		},
		call: function(req) {
			let a = req.args;
			let task = pending_summary();
			if (task != null) { req.reply(fail('busy', '已有网络配置任务正在执行', { task: task })); return null; }
			let rev = config_revision();
			if (a.base_revision != rev) { req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev })); return null; }

			let netCfg = read_config('network');
			let dhcpCfg = read_config('dhcp');
			let fwCfg = read_config('firewall');
			let rt = runtime_interfaces();
			let zones = [];
			for (let k in fwCfg) if (fwCfg[k]['.type'] == 'zone' && type(fwCfg[k].name) == 'string')
				push(zones, { name: fwCfg[k].name });
			let zoneMap = zone_of_network(fwCfg);
			let plan = validate_local_network_change(a, netCfg, dhcpCfg, rt.map, zones, zoneMap, a.section ?? '');

			if (!plan.ok) { req.reply(plan); return null; }
			if (plan.no_change) { req.reply(fail('no_change', '网络接口配置没有变化')); return null; }

			let rawNetwork = read_text(NETWORK_FILE);
			let rawDhcp = read_text(DHCP_FILE);
			let rawFirewall = read_text(FIREWALL_FILE);
			if (rawNetwork == null || rawDhcp == null || rawFirewall == null) { req.reply(fail('config_unreadable', '无法读取 network/dhcp/firewall 配置')); return null; }

			let creating = (a.section ?? '') == '';
			let name = plan.name;
			let applyFn = function() { apply_local_network_uci(plan, creating); };
			let verifyFn = function() {
				let nc = read_config('network')[name];
				let dc = read_config('dhcp')[name];
				return nc != null && nc['.type'] == 'interface' && (nc.device ?? '') == plan.device
					&& (nc.proto ?? '') == 'static' && (cidr_of_lan(nc, nc.netmask)?.cidr ?? '') == plan.ipaddr
					&& dc != null && dc['.type'] == 'dhcp' && (dc.ignore != '1') == plan.dhcp_enabled;
			};

			return commit_dhcp_transaction(req, 'local_network', name, rawNetwork, rawDhcp, rawFirewall, applyFn, verifyFn, '本地网络接口');
		}
	},

	delete_local_network: {
		args: { section: '', base_revision: '', timeout: 0 },
		call: function(req) {
			let a = req.args;
			let task = pending_summary();
			if (task != null) { req.reply(fail('busy', '已有网络配置任务正在执行', { task: task })); return null; }
			let rev = config_revision();
			if (a.base_revision != rev) { req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev })); return null; }

			let section = a.section ?? '';
			let netCfg = read_config('network');
			let sec = netCfg[section];
			let fwCfg = read_config('firewall');
			let zoneMap = zone_of_network(fwCfg);
			if (!sec || sec['.type'] != 'interface') { req.reply(fail('interface_not_found', '网络接口不存在')); return null; }
			if (section == LAN || section == 'loopback' || section == 'wan' || section == 'wan6' || section == 'wan2'
				|| (zoneMap[section] ?? '') == 'wan' || (sec.proto ?? '') != 'static')
				{ req.reply(fail('interface_not_editable', '不能删除主网络、WAN 或非静态本地接口')); return null; }

			let wl = read_config('wireless');
			let usedBy = [];
			for (let k in wl)
				if (wl[k]['.type'] == 'wifi-iface' && index(as_array(wl[k].network), section) >= 0)
					push(usedBy, k);
			if (length(usedBy) > 0) { req.reply(fail('interface_in_use_by_wifi', `接口 ${section} 被 Wi-Fi SSID 使用`, { ssids: usedBy })); return null; }

			let rawNetwork = read_text(NETWORK_FILE);
			let rawDhcp = read_text(DHCP_FILE);
			let rawFirewall = read_text(FIREWALL_FILE);
			if (rawNetwork == null || rawDhcp == null || rawFirewall == null) { req.reply(fail('config_unreadable', '无法读取 network/dhcp/firewall 配置')); return null; }

			let applyFn = function() {
				let c = uci.cursor();
				if (!c.load('network')) die('无法读取 network 配置');
				c.delete('network', section);
				if (!c.commit('network')) die('提交 network 配置失败');
				let d = uci.cursor();
				if (!d.load('dhcp')) die('无法读取 dhcp 配置');
				let got = d.get_all('dhcp', section);
				if (got != null && got['.type'] == 'dhcp') {
					d.delete('dhcp', section);
					if (!d.commit('dhcp')) die('提交 dhcp 配置失败');
				}
				apply_zone_membership(section, '');
			};
			let verifyFn = function() { return read_config('network')[section] == null; };
			return commit_dhcp_transaction(req, 'local_network', section, rawNetwork, rawDhcp, rawFirewall, applyFn, verifyFn, '本地网络接口');
		}
	},

	/* Multiple WAN default route priority via netifd interface metric. */
	save_wan_metric: {
		args: { name: '', base_revision: '', metric: '', timeout: 0 },
		call: function(req) {
			let a = req.args;
			let task = pending_summary(); if (task != null) { req.reply(fail('busy', '已有网络配置任务正在执行', { task: task })); return null; }
			let rev = config_revision(); if (a.base_revision != rev) { req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev })); return null; }
			let netCfg = read_config('network');
			let name = a.name ?? '';
			let cfg = netCfg[name];
			if (!cfg || cfg['.type'] != 'interface') { req.reply(fail('wan_not_found', 'WAN 接口不存在')); return null; }
			let zone = zone_of_network(read_config('firewall'))[name] ?? '';
			if (zone != 'wan') { req.reply(fail('wan_not_editable', '只能调整属于 wan 防火墙区域的上网接口优先级')); return null; }
			let raw = `${a.metric ?? ''}`;
			let value = null;
			if (raw != '') {
				if (match(raw, /^[0-9]{1,5}$/) == null || int(raw) < 1 || int(raw) > 65535) { req.reply(fail('invalid_metric', '路由 metric 必须是 1–65535 的整数，留空表示使用默认值')); return null; }
				value = int(raw);
			}
			let cur = cfg.metric != null && cfg.metric != '' ? int(cfg.metric) : null;
			if (cur == value) { req.reply(fail('no_change', 'WAN 优先级没有变化')); return null; }
			let rawNetwork = read_text(NETWORK_FILE); let rawDhcp = read_text(DHCP_FILE);
			if (rawNetwork == null || rawDhcp == null) { req.reply(fail('config_unreadable', '无法读取 network/dhcp 配置')); return null; }
			let applyFn = function() {
				let c = uci.cursor(); if (!c.load('network')) die('无法读取 network 配置');
				if (value == null) c.delete('network', name, 'metric'); else c.set('network', name, 'metric', `${value}`);
				if (!c.commit('network')) die('提交 network 配置失败');
			};
			let verifyFn = function() {
				let got = read_config('network')[name];
				if (got == null) return false;
				let gv = got.metric != null && got.metric != '' ? int(got.metric) : null;
				return gv == value;
			};
			return commit_dhcp_transaction(req, 'wan_priority', name, rawNetwork, rawDhcp, null, applyFn, verifyFn, 'WAN 默认路由优先级');
		}
	},

	/* LAN IPv6 service switches: prefix assignment, RA and DHCPv6. */
	update_lan_ipv6: {
		args: { base_revision: '', enabled: '', prefix_len: '', ra: '', dhcpv6: '', timeout: 0 },
		call: function(req) {
			let a = req.args;
			let task = pending_summary();
			if (task != null) { req.reply(fail('busy', '已有网络配置任务正在执行', { task: task })); return null; }
			let rev = config_revision();
			if (a.base_revision != rev) { req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev })); return null; }

			let netCfg = read_config('network');
			let dhcpCfg = read_config('dhcp');
			let lan = netCfg[LAN];
			let dsec = dhcpCfg[LAN];
			if (!lan || lan['.type'] != 'interface' || !dsec || dsec['.type'] != 'dhcp') {
				req.reply(fail('unsupported', '找不到主网络 lan 或其 DHCP 配置'));
				return null;
			}

			let wantEnabled = a.enabled == '1' || a.enabled === true || a.enabled == 'true';
			let curEnabled = lan.ip6assign != null && lan.ip6assign != '';
			let curPrefix = int(lan.ip6assign ?? 0);
			let curRa = (dsec.ra ?? 'disabled') != 'disabled';
			let curDhcp6 = (dsec.dhcpv6 ?? 'disabled') != 'disabled';
			let prefix = curPrefix;
			let wantRa = curRa;
			let wantDhcp6 = curDhcp6;

			if (a.enabled != null && a.enabled != '') {
				if (a.enabled == '1' || a.enabled === true || a.enabled == 'true') wantEnabled = true;
				else if (a.enabled == '0' || a.enabled === false || a.enabled == 'false') wantEnabled = false;
				else { req.reply(fail('invalid_ipv6_enabled', 'IPv6 开关必须是 1 或 0')); return null; }
			}

			if (wantEnabled) {
				prefix = int(a.prefix_len);

				if (a.prefix_len == null || a.prefix_len == '' || prefix < 1 || prefix > 128) {
					req.reply(fail('invalid_ipv6_prefix', 'IPv6 前缀长度须在 1–128 之间'));
					return null;
				}

				if (a.ra != null && a.ra != '') wantRa = a.ra == '1' || a.ra === true || a.ra == 'true';
				if (a.dhcpv6 != null && a.dhcpv6 != '') wantDhcp6 = a.dhcpv6 == '1' || a.dhcpv6 === true || a.dhcpv6 == 'true';
			}
			else {
				wantRa = false;
				wantDhcp6 = false;
			}

			let noChange = curEnabled == wantEnabled
				&& (!wantEnabled || (curPrefix == prefix && curRa == wantRa && curDhcp6 == wantDhcp6));
			if (noChange) { req.reply(fail('no_change', 'IPv6 配置没有变化')); return null; }

			let rawNetwork = read_text(NETWORK_FILE);
			let rawDhcp = read_text(DHCP_FILE);
			if (rawNetwork == null || rawDhcp == null) { req.reply(fail('config_unreadable', '无法读取 network/dhcp 配置')); return null; }

			let applyFn = function() {
				let c = uci.cursor();
				if (!c.load('network')) die('无法读取 network 配置');
				if (wantEnabled) c.set('network', LAN, 'ip6assign', `${prefix}`); else c.delete('network', LAN, 'ip6assign');
				if (!c.commit('network')) die('提交 network 配置失败');
				let d = uci.cursor();
				if (!d.load('dhcp')) die('无法读取 dhcp 配置');
				d.set('dhcp', LAN, 'ra', wantRa ? 'server' : 'disabled');
				d.set('dhcp', LAN, 'dhcpv6', wantDhcp6 ? 'server' : 'disabled');
				if (!d.commit('dhcp')) die('提交 dhcp 配置失败');
			};
			let verifyFn = function() {
				let nc = read_config('network')[LAN];
				let dc = read_config('dhcp')[LAN];
				let gotPrefix = int(nc?.ip6assign ?? 0);
				return (nc != null) && (wantEnabled ? gotPrefix == prefix : (nc.ip6assign == null || nc.ip6assign == ''))
					&& (dc?.ra ?? 'disabled') == (wantRa ? 'server' : 'disabled')
					&& (dc?.dhcpv6 ?? 'disabled') == (wantDhcp6 ? 'server' : 'disabled');
			};

			return commit_dhcp_transaction(req, 'ipv6', LAN, rawNetwork, rawDhcp, null, applyFn, verifyFn, 'IPv6 配置');
		}
	},

	save_firewall_zone: {
		args: { section: '', base_revision: '', name: '', networks: '', input: 'REJECT', output: 'ACCEPT', forward: 'REJECT', masq: '', mtu_fix: '', allow_wan: '', timeout: 0 },
		call: function(req) {
			let a = req.args;
			let task = pending_summary(); if (task != null) { req.reply(fail('busy', '已有网络配置任务正在执行', { task: task })); return null; }
			let rev = config_revision(); if (a.base_revision != rev) { req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev })); return null; }
			let netCfg = read_config('network'); let fwCfg = read_config('firewall');
			let plan = validate_zone_change(a, netCfg, fwCfg, a.section ?? '');
			if (!plan.ok) { req.reply(plan); return null; }
			if (plan.no_change) { req.reply(fail('no_change', '防火墙区域没有变化')); return null; }
			let rawNetwork = read_text(NETWORK_FILE); let rawDhcp = read_text(DHCP_FILE); let rawFirewall = read_text(FIREWALL_FILE);
			if (rawNetwork == null || rawDhcp == null || rawFirewall == null) { req.reply(fail('config_unreadable', '无法读取 network/dhcp/firewall 配置')); return null; }
			let creating = (a.section ?? '') == '';
			let applyFn = function() { apply_firewall_zone(plan, fwCfg, creating); };
			let verifyFn = function() {
				let z = null;
				for (let k in read_config('firewall')) {
					let sec = read_config('firewall')[k];
					if (sec['.type'] == 'zone' && sec.name == plan.name) z = sec;
				}
				if (z == null) return false;
				return z.input == plan.input && z.output == plan.output && z.forward == plan.forward
					&& dns_array_equal(as_array(z.network), plan.networks) && firewall_runtime_up();
			};
			return commit_dhcp_transaction(req, 'firewall_zone', plan.name, rawNetwork, rawDhcp, rawFirewall, applyFn, verifyFn, '防火墙区域');
		}
	},

	delete_firewall_zone: {
		args: { section: '', base_revision: '', timeout: 0 },
		call: function(req) {
			let a = req.args; let task = pending_summary(); if (task != null) { req.reply(fail('busy', '已有网络配置任务正在执行', { task: task })); return null; }
			let rev = config_revision(); if (a.base_revision != rev) { req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev })); return null; }
			let fwCfg = read_config('firewall'); let sec = fwCfg[a.section ?? ''];
			if (!sec || sec['.type'] != 'zone') { req.reply(fail('zone_not_found', '防火墙区域不存在')); return null; }
			if (sec.name == 'lan' || sec.name == 'wan') { req.reply(fail('zone_builtin', '不能删除内置 lan/wan 区域')); return null; }
			if (length(as_array(sec.network)) > 0) { req.reply(fail('zone_has_networks', '请先把该区域内的接口移出', { networks: as_array(sec.network) })); return null; }
			for (let k in fwCfg) {
				if (fwCfg[k]['.type'] == 'redirect' && k != 'nm_dmz' && (fwCfg[k].src == sec.name || fwCfg[k].dest == sec.name)) { req.reply(fail('zone_in_use_by_redirect', '区域仍被端口转发规则引用')); return null; }
			}
			let rawNetwork = read_text(NETWORK_FILE); let rawDhcp = read_text(DHCP_FILE); let rawFirewall = read_text(FIREWALL_FILE);
			if (rawNetwork == null || rawDhcp == null || rawFirewall == null) { req.reply(fail('config_unreadable', '无法读取 network/dhcp/firewall 配置')); return null; }
			let sid = a.section;
			let applyFn = function() {
				let c = uci.cursor(); if (!c.load('firewall')) die('无法读取 firewall 配置');
				for (let k in fwCfg) {
					let f = fwCfg[k];
					if (f['.type'] == 'forwarding' && (f.src == sec.name || f.dest == sec.name))
						c.delete('firewall', k);
				}
				c.delete('firewall', sid); if (!c.commit('firewall')) die('提交 firewall 配置失败');
			};
			let verifyFn = function() { return read_config('firewall')[sid] == null && firewall_runtime_up(); };
			return commit_dhcp_transaction(req, 'firewall_zone', sec.name ?? sid, rawNetwork, rawDhcp, rawFirewall, applyFn, verifyFn, '防火墙区域');
		}
	},

	save_redirect: {
		args: { section: '', base_revision: '', name: '', proto: 'tcp', ext_port: '', dest_ip: '', dest_port: '', enabled: '1', timeout: 0 },
		call: function(req) {
			let a = req.args; let task = pending_summary(); if (task != null) { req.reply(fail('busy', '已有网络配置任务正在执行', { task: task })); return null; }
			let rev = config_revision(); if (a.base_revision != rev) { req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev })); return null; }
			let netCfg = read_config('network'); let fwCfg = read_config('firewall');
			let plan = validate_redirect_change(a, netCfg, fwCfg, a.section ?? '');
			if (!plan.ok) { req.reply(plan); return null; }
			if (plan.no_change) { req.reply(fail('no_change', '端口转发规则没有变化')); return null; }
			let rawNetwork = read_text(NETWORK_FILE); let rawDhcp = read_text(DHCP_FILE); let rawFirewall = read_text(FIREWALL_FILE);
			if (rawNetwork == null || rawDhcp == null || rawFirewall == null) { req.reply(fail('config_unreadable', '无法读取 network/dhcp/firewall 配置')); return null; }
			let creating = (a.section ?? '') == '';
			let applyFn = function() { apply_redirect(plan, creating); };
			let verifyFn = function() {
				let found = null;
				for (let k in read_config('firewall')) {
					let sec = read_config('firewall')[k];
					if (sec['.type'] == 'redirect' && k != 'nm_dmz' && sec.name == plan.name && sec.src_dport == plan.ext_port && sec.dest_ip == plan.dest_ip) found = sec;
				}
				return found != null && found.proto == plan.proto && (found.dest_port ?? '') == plan.dest_port && firewall_runtime_up();
			};
			return commit_dhcp_transaction(req, 'port_forward', plan.name, rawNetwork, rawDhcp, rawFirewall, applyFn, verifyFn, '端口转发');
		}
	},

	delete_redirect: {
		args: { section: '', base_revision: '', timeout: 0 },
		call: function(req) {
			let a = req.args; let task = pending_summary(); if (task != null) { req.reply(fail('busy', '已有网络配置任务正在执行', { task: task })); return null; }
			let rev = config_revision(); if (a.base_revision != rev) { req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev })); return null; }
			let fwCfg = read_config('firewall'); let sec = fwCfg[a.section ?? ''];
			if (!sec || sec['.type'] != 'redirect' || a.section == 'nm_dmz') { req.reply(fail('redirect_not_found', '端口转发规则不存在')); return null; }
			let rawNetwork = read_text(NETWORK_FILE); let rawDhcp = read_text(DHCP_FILE); let rawFirewall = read_text(FIREWALL_FILE);
			if (rawNetwork == null || rawDhcp == null || rawFirewall == null) { req.reply(fail('config_unreadable', '无法读取 network/dhcp/firewall 配置')); return null; }
			let sid = a.section;
			let applyFn = function() {
				let c = uci.cursor(); if (!c.load('firewall')) die('无法读取 firewall 配置');
				c.delete('firewall', sid); if (!c.commit('firewall')) die('提交 firewall 配置失败');
			};
			let verifyFn = function() { return read_config('firewall')[sid] == null && firewall_runtime_up(); };
			return commit_dhcp_transaction(req, 'port_forward', sec.name ?? sid, rawNetwork, rawDhcp, rawFirewall, applyFn, verifyFn, '端口转发');
		}
	},

	save_dmz: {
		args: { base_revision: '', enabled: '0', dest_ip: '', timeout: 0 },
		call: function(req) {
			let a = req.args; let task = pending_summary(); if (task != null) { req.reply(fail('busy', '已有网络配置任务正在执行', { task: task })); return null; }
			let rev = config_revision(); if (a.base_revision != rev) { req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev })); return null; }
			let netCfg = read_config('network'); let fwCfg = read_config('firewall');
			let current = fwCfg['nm_dmz'] ?? null;
			let plan = validate_dmz_change(a, netCfg);
			if (!plan.ok) { req.reply(plan); return null; }
			let curEnabled = current != null && current.enabled != '0';
			if (curEnabled == plan.enabled && (!plan.enabled || (current.dest_ip ?? '') == plan.dest_ip)) { req.reply(fail('no_change', 'DMZ 配置没有变化')); return null; }
			let rawNetwork = read_text(NETWORK_FILE); let rawDhcp = read_text(DHCP_FILE); let rawFirewall = read_text(FIREWALL_FILE);
			if (rawNetwork == null || rawDhcp == null || rawFirewall == null) { req.reply(fail('config_unreadable', '无法读取 network/dhcp/firewall 配置')); return null; }
			let applyFn = function() { apply_dmz(plan, current); };
			let verifyFn = function() {
				let d = read_config('firewall')['nm_dmz'] ?? null;
				if (!plan.enabled) return d == null && firewall_runtime_up();
				return d != null && d['.type'] == 'redirect' && d.dest_ip == plan.dest_ip && d.proto == 'all' && firewall_runtime_up();
			};
			return commit_dhcp_transaction(req, 'dmz', plan.enabled ? plan.dest_ip : 'off', rawNetwork, rawDhcp, rawFirewall, applyFn, verifyFn, 'DMZ');
		}
	},

	save_vlan: {
		args: { section: '', base_revision: '', name: '', ifname: '', vid: '', timeout: 0 },
		call: function(req) {
			let a = req.args;
			let task = pending_summary(); if (task != null) { req.reply(fail('busy', '已有网络配置任务正在执行', { task: task })); return null; }
			let rev = config_revision(); if (a.base_revision != rev) { req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev })); return null; }
			let netCfg = read_config('network');
			let plan = validate_vlan_change(a, netCfg, a.section ?? '');
			if (!plan.ok) { req.reply(plan); return null; }
			if (plan.no_change) { req.reply(fail('no_change', 'VLAN 配置没有变化')); return null; }
			let rawNetwork = read_text(NETWORK_FILE); let rawDhcp = read_text(DHCP_FILE);
			if (rawNetwork == null || rawDhcp == null) { req.reply(fail('config_unreadable', '无法读取 network/dhcp 配置')); return null; }
			let creating = (a.section ?? '') == '';
			let applyFn = function() { apply_vlan(plan, creating); };
			let verifyFn = function() {
				let got = null;
				for (let k in read_config('network')) {
					let sec = read_config('network')[k];
					if (sec['.type'] == 'device' && sec.type == '8021q' && sec.name == plan.name) got = sec;
				}
				return got != null && (got.ifname ?? '') == plan.ifname && int(got.vid ?? 0) == plan.vid;
			};
			return commit_dhcp_transaction(req, 'vlan', plan.name, rawNetwork, rawDhcp, null, applyFn, verifyFn, 'VLAN 子接口');
		}
	},

	delete_vlan: {
		args: { section: '', base_revision: '', timeout: 0 },
		call: function(req) {
			let a = req.args;
			let task = pending_summary(); if (task != null) { req.reply(fail('busy', '已有网络配置任务正在执行', { task: task })); return null; }
			let rev = config_revision(); if (a.base_revision != rev) { req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev })); return null; }
			let netCfg = read_config('network'); let sec = netCfg[a.section ?? ''];
			if (!sec || sec['.type'] != 'device' || sec.type != '8021q') { req.reply(fail('vlan_not_found', 'VLAN 子接口不存在')); return null; }
			for (let k in netCfg)
				if (netCfg[k]['.type'] == 'interface' && (netCfg[k].device ?? '') == sec.name)
					{ req.reply(fail('vlan_in_use', `VLAN ${sec.name} 仍被接口 ${k} 使用`, { iface: k })); return null; }
			let rawNetwork = read_text(NETWORK_FILE); let rawDhcp = read_text(DHCP_FILE);
			if (rawNetwork == null || rawDhcp == null) { req.reply(fail('config_unreadable', '无法读取 network/dhcp 配置')); return null; }
			let sid = a.section;
			let applyFn = function() {
				let c = uci.cursor(); if (!c.load('network')) die('无法读取 network 配置');
				c.delete('network', sid); if (!c.commit('network')) die('提交 network 配置失败');
			};
			let verifyFn = function() { return read_config('network')[sid] == null; };
			return commit_dhcp_transaction(req, 'vlan', sec.name ?? sid, rawNetwork, rawDhcp, null, applyFn, verifyFn, 'VLAN 子接口');
		}
	},

	save_port_role: {
		args: { port: '', base_revision: '', role: '', timeout: 0 },
		call: function(req) {
			let a = req.args;
			let task = pending_summary(); if (task != null) { req.reply(fail('busy', '已有网络配置任务正在执行', { task: task })); return null; }
			let rev = config_revision(); if (a.base_revision != rev) { req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev })); return null; }
			let netCfg = read_config('network'); let fwCfg = read_config('firewall');
			let zoneMap = zone_of_network(fwCfg);
			let plan = port_role_plan(a, netCfg, fwCfg, a.port ?? '', a.role ?? '', zoneMap);
			if (!plan.ok) { req.reply(plan); return null; }
			if (plan.no_change) { req.reply(fail('no_change', '端口角色没有变化')); return null; }
			let rawNetwork = read_text(NETWORK_FILE); let rawDhcp = read_text(DHCP_FILE); let rawFirewall = read_text(FIREWALL_FILE);
			if (rawNetwork == null || rawDhcp == null || rawFirewall == null) { req.reply(fail('config_unreadable', '无法读取 network/dhcp/firewall 配置')); return null; }
			let applyFn = function() { apply_port_role(plan); };
			let verifyFn = function() {
				let nc = read_config('network'); let fc = read_config('firewall'); let zm = zone_of_network(fc);
				let port = plan.port;
				let bridgeHit = false;

				for (let k in nc)
					if (nc[k]['.type'] == 'device' && nc[k].type == 'bridge' && index(as_array(nc[k].ports), port) >= 0)
						bridgeHit = true;

				let directOwner = null;
				for (let k in nc)
					if (nc[k]['.type'] == 'interface' && (nc[k].device ?? '') == port)
						directOwner = k;

				if (plan.role == 'lan') return bridgeHit && directOwner == null;
				if (plan.role == 'wan') return !bridgeHit && nc[plan.create_iface] != null
					&& (nc[plan.create_iface].device ?? '') == port && (zm[plan.create_iface] ?? '') == 'wan' && firewall_runtime_up();
				return !bridgeHit && directOwner == null && firewall_runtime_up();
			};
			return commit_dhcp_transaction(req, 'port_role', `${plan.port}->${plan.role}`, rawNetwork, rawDhcp, rawFirewall, applyFn, verifyFn, '端口角色');
		}
	},

	save_dns: {
		args: { base_revision: '', mode: '', servers: '', doh_url: '', doh_bootstrap: '', timeout: 0 },
		call: function(req) {
			let a = req.args;
			let task = pending_summary(); if (task != null) { req.reply(fail('busy', '已有网络配置任务正在执行', { task: task })); return null; }
			let rev = config_revision(); if (a.base_revision != rev) { req.reply(fail('conflict', '网络配置已被其他操作修改，请刷新后重试', { revision: rev })); return null; }
			let dhcpCfg = read_config('dhcp');
			let dohCfg = read_config('https-dns-proxy');
			let plan = validate_dns_change(a, dhcpCfg, dohCfg);
			if (!plan.ok) { req.reply(plan); return null; }
			if (plan.no_change) { req.reply(fail('no_change', 'DNS 配置没有变化')); return null; }
			let rawNetwork = read_text(NETWORK_FILE); let rawDhcp = read_text(DHCP_FILE); let rawFirewall = read_text(FIREWALL_FILE); let rawDoh = read_text(DOH_FILE);
			if (rawNetwork == null || rawDhcp == null || rawFirewall == null) { req.reply(fail('config_unreadable', '无法读取 network/dhcp/firewall 配置')); return null; }
			let applyFn = function() { apply_dns_choice(plan); };
			let verifyFn = function() {
				let st = get_dns_state(read_config('dhcp'), read_config('https-dns-proxy'));
				if (plan.mode == 'auto') return st.mode == 'auto';
				if (plan.mode == 'custom') return st.mode == 'custom' && dns_array_equal(st.servers, plan.servers);
				if (st.mode != 'doh' || st.doh.url != plan.doh_url || st.doh.bootstrap != plan.doh_bootstrap) return false;
				for (let i = 0; i < 20; i++) {
					let up = run_cmd('pidof https-dns-proxy >/dev/null 2>&1 && echo nm_doh_up');
					if (index(up, 'nm_doh_up') >= 0) return true;
					run_cmd('sleep 1');
				}
				return false;
			};
			return commit_dhcp_transaction(req, 'dns', plan.mode, rawNetwork, rawDhcp, rawFirewall, applyFn, verifyFn, 'DNS 配置', rawDoh);
		}
	},

	clear_conflict: {
		args: {},
		call: function(req) {
			run_cmd('rm -f ' + shell_quote(STATE_DIR + '/conflict'));
			req.reply({ ok: true });
		}
	},

	confirm: {
		args: { task: '' },
		call: function(req) {
			let id = req.args.task;
			let task = pending_summary();

			if (task == null || task.id != id || task.phase != 'pending_confirm') {
				req.reply(fail('task_not_found', '待确认任务不存在或已结束'));
				return null;
			}

			if (task.deadline != null && time() > task.deadline) {
				req.reply(fail('task_expired', '确认时间已过，配置正在自动回滚'));
				return null;
			}

			let meta = {
				kind: task.kind,
				target: task.target,
				needs_final: task.needs_final,
				old_host: task.old_host,
				new_host: task.new_host,
				old_cidr: task.old_cidr,
				new_cidr: task.new_cidr
			};

			let out = run_txn_helper('confirm', id);

			if (index(out, 'OK') < 0) {
				req.reply(fail('confirm_failed', trim(out) || '确认失败，请刷新后重试'));
				return null;
			}

			req.reply({
				ok: true,
				status: 'confirmed',
				task: id,
				kind: meta.kind,
				target: meta.target,
				needs_final: meta.needs_final,
				old_host: meta.old_host,
				new_host: meta.new_host,
				old_cidr: meta.old_cidr,
				new_cidr: meta.new_cidr,
				revision: config_revision()
			});
			return null;
		}
	},

	rollback: {
		args: { task: '' },
		call: function(req) {
			let id = req.args.task;
			let task = pending_summary();

			if (task == null || task.id != id || task.phase != 'pending_confirm') {
				req.reply(fail('task_not_found', '待确认任务不存在或已结束'));
				return null;
			}

			let out = run_txn_helper('rollback', id);

			if (index(out, 'OK') < 0) {
				req.reply(fail('rollback_failed', trim(out) || '回滚失败，请检查设备网络配置'));
				return null;
			}

			req.reply({
				ok: true,
				status: 'rolled_back',
				task: id,
				revision: config_revision()
			});
			return null;
		}
	}
};

return { 'network.manager': methods };
