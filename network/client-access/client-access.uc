#!/usr/bin/ucode
// SPDX-License-Identifier: MIT
'use strict';
const fs = require('fs');
const marker = 'client-access:v1';
const conflict = '上网控制规则冲突或状态异常，未修改';
const topology = '无法确认当前 LAN 和 WAN 区域，请检查防火墙';
const failure = '读取或更新上网控制失败，请检查 nftables';

// Only constant commands are passed to popen. All mutations use a single
// nft transaction on stdin; never put RPC or device data on a shell line.
function read(cmd) {
	let p = fs.popen(cmd, 'r');
	if (!p) die(failure);
	let text = p.read('all');
	if (p.close() !== 0 || type(text) != 'string') die(failure);
	return text;
}
function commit(batch) {
	let p = fs.popen('/usr/sbin/nft -f -', 'w');
	if (!p) die(failure);
	let n = p.write(batch);
	if (p.close() !== 0 || n != length(batch)) die(failure);
}
function listing(cmd) {
	let rows = json(read(cmd)).nftables;
	if (type(rows) != 'array' || rows[0]?.metainfo?.json_schema_version !== 1) die(failure);
	return rows;
}
function normalize(s) {
	if (type(s) != 'string' || length(s) != 17 || !match(s, /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/i) ||
	    (hex(substr(s,0,2)) & 1) || s == '00:00:00:00:00:00') return null;
	return uc(s);
}
function validDevice(d) {
	return type(d) == 'string' && match(d, /^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}$/) && d != 'lo';
}
// Accept only unconditional-by-family, exact interface dispatches from
// the loaded fw4 chain. Subnet qualifications and wildcards are unsafe.
function zonePairs(rows) {
	let zones = {}, seen = {}, pairs = [], forward = false;
	for (let row in rows) {
		let c = row.chain, r = row.rule, expr = r?.expr;
		if (c?.name == 'forward' && c.hook == 'forward' && c.prio === 0) forward = true;
		if (!r || !length(expr)) continue;
		let z = match(expr[length(expr)-1]?.jump?.target || '', /^forward_(.+)$/);
		if (!z) continue;
		let m = expr[0]?.match;
		if (length(expr) != 2 || m?.left?.meta?.key != 'iifname' || m.op != '==' || zones[z[1]]) die(topology);
		let devices = type(m.right) == 'string' ? [ m.right ] : m.right?.set;
		if (type(devices) != 'array' || !length(devices)) die(topology);
		for (let d in devices) {
			if (!validDevice(d) || seen[d]) die(topology);
			seen[d] = true;
		}
		zones[z[1]] = devices;
	}
	if (!forward || !zones.lan || !zones.wan || length(zones.lan)*length(zones.wan) > 64) die(topology);
	for (let src in zones.lan) for (let dst in zones.wan) push(pairs, src + ' ' + dst);
	return sort(pairs);
}
function current() {
	return zonePairs(listing('/usr/sbin/nft -j list chain inet fw4 forward'));
}
function onSubnet(ip, cidr) {
	let parts = split(cidr, '/'), a = iptoarr(ip), b = iptoarr(parts[0]), bits = int(parts[1]);
	if (length(a) != 4 || length(b) != 4 || !(bits > 0 && bits <= 32)) return false;
	for (let i = 0; bits > 0; i++, bits -= 8)
		if ((a[i] ^ b[i]) >> (bits >= 8 ? 0 : 8-bits)) return false;
	return true;
}
function known(mac, pairs, neighbors, leases, routes, now) {
	let lan = {};
	for (let pair in pairs) lan[split(pair,' ')[0]] = true;
	for (let line in split(neighbors, '\n')) {
		let f = split(trim(line), /\s+/);
		if (f[1] == 'dev' && lan[f[2]] && f[3] == 'lladdr' && normalize(f[4]) === mac &&
		    match(line, /\b(REACHABLE|STALE|PROBE|DELAY|PERMANENT)\s*$/)) return true;
	}
	for (let line in split(leases, '\n')) {
		let f = split(trim(line), /\s+/);
		if (normalize(f[1]) !== mac || !match(f[0], /^\d+$/) || (int(f[0]) && int(f[0]) <= now)) continue;
		for (let route in split(routes, '\n')) {
			let r = split(trim(route), /\s+/);
			if (r[1] == 'dev' && lan[r[2]] && match(route, / scope link /) && onSubnet(f[2], r[0])) return true;
		}
	}
	return false;
}
function checkClient(mac, pairs) {
	for (let file in fs.glob('/sys/class/net/*/address'))
		if (normalize(trim(fs.readfile(file) || '')) === mac) die('不能暂停路由器自身');
	if (!known(mac, pairs, read('ip neigh show'), fs.readfile('/tmp/dhcp.leases') || '', read('ip -4 route show'), time()))
		die('未找到该局域网设备，请确认设备已连接');
}
function decode(rows) {
	let table, chain, set, pairs = [], paused = [];
	for (let row in rows) {
		if (row.metainfo) continue;
		if (row.table && !table) { table = row.table; continue; }
		if (row.chain && !chain) { chain = row.chain; continue; }
		if (row.set && !set) { set = row.set; continue; }
		let r = row.rule, e = r?.expr;
		if (r?.chain != 'restrict' || length(e) != 4 || e[0]?.match?.left?.meta?.key != 'iifname' ||
		    e[1]?.match?.left?.meta?.key != 'oifname' || e[0].match.op != '==' || e[1].match.op != '==' ||
		    e[2]?.match?.left?.payload?.protocol != 'ether' || e[2].match.left.payload.field != 'saddr' ||
		    e[2].match.op != '==' || e[2].match.right != '@paused' || !exists(e[3], 'drop')) die(conflict);
		let src = e[0].match.right, dst = e[1].match.right;
		if (!validDevice(src) || !validDevice(dst) || src == dst) die(conflict);
		push(pairs, src + ' ' + dst);
	}
	if (table?.family != 'inet' || table.name != 'client_access' || table.comment != marker ||
	    type(table.handle) != 'int' || table.handle <= 0 || length(table.flags) ||
	    chain?.name != 'restrict' || chain.hook != 'forward' || chain.type != 'filter' || chain.prio !== -5 ||
	    chain.policy != 'accept' || !length(pairs) || set?.name != 'paused' || set.type != 'ether_addr' ||
	    length(set.flags) != 1 || set.flags[0] != 'timeout' || (exists(set,'elem') && type(set.elem) != 'array')) die(conflict);
	for (let item in set.elem || []) {
		let mac = normalize(item.elem?.val), remaining = item.elem?.expires;
		if (!mac || type(remaining) != 'int' || remaining < 0 || remaining > 3600) die(conflict);
		push(paused, { mac, remaining:remaining || 1 });
	}
	return { handle:table.handle, pairs:sort(pairs), paused };
}
function state() {
	for (let row in listing('/usr/sbin/nft -j list tables'))
		if (row.table?.name == 'client_access' && row.table.family == 'inet')
			return decode(listing('/usr/sbin/nft -j list table inet client_access'));
	return { paused:[], pairs:[] };
}
function createTable(pairs) {
	let batch = `create table inet client_access { comment "${marker}"; }\n` +
		'add set inet client_access paused { type ether_addr; flags timeout; }\n' +
		'add chain inet client_access restrict { type filter hook forward priority -5; policy accept; }\n';
	for (let pair in pairs) {
		let d = split(pair,' ');
		batch += `add rule inet client_access restrict iifname "${d[0]}" oifname "${d[1]}" ether saddr @paused drop\n`;
	}
	return batch;
}
function removeTable(s) {
	if (s.handle) commit(`delete table inet handle ${s.handle}\n`);
}
function matches(s, pairs) { return join(',', s.pairs) == join(',', pairs); }
function reconcile(s) {
	if (!s.handle) return true;
	try { if (matches(s, current())) return true; } catch (e) {}
	removeTable(s);
	return false;
}
function error(e) {
	return { ok:false, error:e.type == 'Error' ? e.message : failure };
}
function status() {
	try {
		let s = state();
		if (s.handle && !matches(s, current())) die(topology);
		return { ok:true, paused:s.paused, error:'' };
	} catch (e) { return { ...error(e), paused:[] }; }
}
function set_pause(args) {
	try {
		let mac = normalize(args.mac), seconds = args.seconds;
		if (!mac || type(seconds) != 'int' || index([0,900,1800,3600], seconds) < 0) die('MAC 地址或暂停时长无效');
		let s = state(), batch = '';
		if (seconds) {
			let pairs = current();
			checkClient(mac, pairs);
			if (s.handle && !matches(s, pairs)) { removeTable(s); die(topology); }
			if (!s.handle) batch = createTable(pairs);
		}
		for (let item in s.paused) if (item.mac === mac)
			batch += `delete element inet client_access paused { ${mac} }\n`;
		if (seconds) batch += `add element inet client_access paused { ${mac} timeout ${seconds}s }\n`;
		if (batch) commit(batch);
		if (seconds) {
			let updated = state();
			if (!reconcile(updated)) die(topology);
			if (!length(filter(updated.paused, item => item.mac === mac))) die(failure);
		}
		return { ok:true, error:'' };
	} catch (e) { return error(e); }
}
if (global.ARGV?.[0] == 'cleanup') removeTable(state());
if (global.ARGV?.[0] == 'reconcile') reconcile(state());
return { status, set_pause };
