// SPDX-License-Identifier: MIT
// Only explicit edits touch flash. Observation history lives in this rpcd VM.
const fs = require('fs');
const cfg = '/etc/client-manager.json';
const oui = '/usr/share/client-manager/oui.tsv';
let history = {}, vendors = {};

function macaddr(s) {
	let m = lc(s || '');
	return match(m, /^[0-9a-f][02468ace](:[0-9a-f]{2}){5}$/) && m != '00:00:00:00:00:00' ? m : null;
}

function profiles() {
	let data = json(fs.readfile(cfg));
	if (type(data) != 'object') die('Invalid profile store');
	return data;
}

function save(a) {
	let mac = macaddr(a.mac);
	if (!mac) return { ok:false, error:'MAC 地址无效' };
	let p = {};
	for (let k in ['alias','manufacturer','model']) {
		if (type(a[k]) != 'string' || length(a[k]) > 128 || match(a[k], /[\x01-\x1f\x7f]/) || index(a[k], chr(0)) >= 0)
			return { ok:false, error:'请填写完整字段，每项最多 128 字节，不能包含控制字符' };
		p[k] = trim(a[k]);
	}
	let all = profiles();
	if (p.alias || p.manufacturer || p.model) all[mac] = p;
	else delete all[mac];
	let tmp = cfg + '.new', data = sprintf('%J', all);
	let f = fs.open(tmp, 'w', 0600);
	if (!f) die('Cannot open profile store');
	let n = f.write(data), closed = f.close();
	if (n != length(data) || !closed || !fs.rename(tmp, cfg)) {
		fs.unlink(tmp);
		die('Cannot save profile store');
	}
	return { ok:true, error:null };
}

function candidate(name) {
	if (match(name, /^(iphone-[0-9]{1,2}(-(pro(-max)?|plus|mini))?|pixel-[0-9]{1,2}a?(-pro)?|galaxy-[samz][0-9]{1,3}(-(ultra|plus|fe))?|redmi-note-[0-9]{1,2}(-pro)?)$/i))
		return replace(name, /-/g, ' ');
	return '';
}

function identify(rows, warnings) {
	let needed = {};
	for (let m, c in rows) {
		let prefix = uc(replace(substr(m, 0, 8), /:/g, ''));
		if (!c.manufacturer && !(hex(prefix) & 0x020000) && !(prefix in vendors)) needed[prefix] = true;
	}
	if (length(needed)) {
		let file = fs.open(oui, 'r');
		if (!file) push(warnings, '本地厂商库不可用');
		else {
			let line;
			while (length(needed) && (line = file.read('line'))) {
				let prefix = substr(line, 0, 6);
				if (needed[prefix]) {
					vendors[prefix] = trim(substr(line, 7));
					delete needed[prefix];
				}
			}
			file.close();
			for (let prefix in needed) vendors[prefix] = '';
		}
	}
	for (let m, c in rows) {
		c.vendor = c.manufacturer || vendors[uc(replace(substr(m, 0, 8), /:/g, ''))] || '';
		c.vendor_source = c.manufacturer ? 'user' : c.vendor ? 'oui' : '';
		c.model = c.model_override || candidate(c.hostname);
		c.model_source = c.model_override ? 'user' : c.model ? 'hostname' : '';
	}
}

function lines(command, warnings, source) {
	let f = fs.popen(command + ' 2>/dev/null', 'r');
	let data = f ? f.read('all') : '';
	if (!f || f.close() != 0) push(warnings, source + ' 不可用');
	return split(trim(data || ''), '\n');
}

function sources(warnings) {
	let db = require('uci').cursor(), bus = require('ubus').connect();
	let denied = {}, allowed = {}, hosts = [], ports = {}, nets = [], wifi = {};
	db.foreach('firewall', 'zone', (z) => {
		let deny = match(z.name || '', /wan/i) || z.masq == '1';
		for (let n in (type(z.network) == 'array' ? z.network : split(z.network || '', /\s+/))) {
			if (deny) denied[n] = true;
			else allowed[n] = true;
		}
	});
	db.foreach('dhcp', 'host', (h) => push(hosts, h));
	let dump = bus.call('network.interface', 'dump', {});
	for (let i in dump?.interface || []) {
		let name = i.interface, d = i.l3_device;
		if (!d || !i.up || i.proto != 'static' || !allowed[name] || denied[name] || match(name, /wan/i)) continue;
		let dev = bus.call('network.device', 'status', { name:d });
		push(nets, { name, dev:d, addresses:i['ipv4-address'] || [] });
		ports[d] = name;
		for (let p in dev?.['bridge-members'] || []) ports[p] = name;
	}
	bus.disconnect();
	if (!length(nets)) push(warnings, '未发现符合条件的局域网接口');
	// iwinfo ubus is hosted by rpcd itself. Use its CLI to avoid self-deadlock.
	for (let p, name in ports) {
		if (!match(p, /^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}$/) || !fs.stat('/sys/class/net/' + p + '/phy80211')) continue;
		let info = join('\n', lines('iwinfo ' + p + ' info', warnings, p));
		let freq = match(info, /\(([0-9.]+) GHz\)/)?.[1];
		wifi[p] = { name, ssid:match(info, /ESSID: "(.*)"/)?.[1] || '',
			band:!freq ? '' : +freq >= 5.925 ? '6 GHz' : +freq >= 4.9 ? '5 GHz' : +freq >= 2.4 ? '2.4 GHz' : '', stations:[] };
		if (match(info, /Mode: Master/)) wifi[p].stations = lines('iwinfo ' + p + ' assoclist', warnings, p);
	}
	let leases = fs.readfile('/tmp/dhcp.leases');
	if (leases == null) push(warnings, 'DHCP 租约不可用');
	return { nets, hosts, wifi, leases:split(leases || '', '\n'),
		neigh:[...lines('ip -4 neigh show', warnings, 'IPv4 邻居表'), ...lines('ip -6 neigh show', warnings, 'IPv6 邻居表')],
		fdb:lines('bridge fdb show dynamic', warnings, '网桥转发表') };
}

function subnet(ip, nets) {
	let bytes = iptoarr(ip || '');
	if (length(bytes) != 4) return null;
	let best = -1, name;
	for (let n in nets) for (let a in n.addresses) {
		if (a.address == ip) return null;
		let base = iptoarr(a.address), bits = +a.mask;
		if (bits <= best || bits < 1 || bits > 32) continue;
		let diff = 0;
		for (let j = 0; j < 4; j++) diff |= (base[j] ^ bytes[j]) >> min(8, max(0, 8 * (j+1) - bits));
		if (!diff) { name = n.name; best = bits; }
	}
	return name;
}

function aggregate(s, users, now, warnings) {
	let rows = {}, devices = {}, networks = {};
	for (let n in s.nets) { devices[n.dev] = n.name; networks[n.name] = true; }
	function row(mac, network) {
		let m = macaddr(mac);
		if (!m) return null;
		let p = users[m] || {};
		if (!rows[m]) rows[m] = { mac:m, hostname:'', alias:p.alias || '', manufacturer:p.manufacturer || '',
			model_override:p.model || '', ipv4:[], ipv6:[], status:'unknown', connection:'unknown', port:'',
			ssid:'', band:'', signal:null, network:'', last_seen:0, expires:0, reserved_ip:'', traffic:null };
		if (network) rows[m].network = network;
		return rows[m];
	}
	for (let m in users) row(m);
	for (let h in s.hosts) {
		let net = subnet(h.ip, s.nets);
		if (!net) continue;
		for (let m in (type(h.mac) == 'array' ? h.mac : split(h.mac || '', /\s+/))) {
			let c = row(m, net);
			if (!c) continue;
			c.reserved_ip = h.ip;
			c.hostname = h.name || '';
		}
	}
	for (let l in s.leases) {
		let a = split(trim(l), /\s+/);
		if (length(a) < 4 || !match(a[0], /^[0-9]+$/)) continue;
		let net = subnet(a[2], s.nets);
		if (!net) continue;
		let c = row(a[1], net);
		if (!c) continue;
		c.expires = +a[0];
		if (a[3] != '*') c.hostname = a[3];
		if (c.expires && c.expires <= now) c.status = 'offline';
		else push(c.ipv4, a[2]);
	}
	for (let l in s.neigh) {
		let a = match(l, /^(\S+) dev (\S+) lladdr (\S+) .*?(REACHABLE|DELAY|PROBE|STALE)\s*$/);
		if (!a || !devices[a[2]]) continue;
		let c = row(a[3], devices[a[2]]);
		if (!c) continue;
		let list = index(a[1], ':') >= 0 ? c.ipv6 : c.ipv4;
		if (index(list, a[1]) < 0) push(list, a[1]);
		if (a[4] == 'REACHABLE') c.status = 'online';
		else if (c.status != 'online' && a[4] != 'STALE') c.status = 'recent';
	}
	for (let l in s.fdb) {
		let a = match(l, /^(\S+) dev (\S+) .*?master (\S+)/);
		if (!a || !devices[a[3]] || match(l, /\b(self|permanent|static|local)\b/)) continue;
		let c = row(a[1], devices[a[3]]);
		if (!c) continue;
		c.port = a[2];
		c.connection = s.wifi[c.port] ? 'wifi' : 'wired';
		if (c.status != 'online') c.status = 'recent';
	}
	for (let port, ap in s.wifi) for (let l in ap.stations) {
		let a = match(l, /^([0-9a-f:]{17})\s+(-?[0-9]+) dBm/i);
		if (!a) continue;
		let c = row(a[1], ap.name);
		if (!c) continue;
		c.status = 'online'; c.port = port; c.connection = 'wifi';
		c.signal = +a[2] < 0 ? +a[2] : null; c.ssid = ap.ssid; c.band = ap.band;
	}
	for (let m, old in history) {
		let age = now - old.last_seen;
		if (age < 0 || age > 86400 || !networks[old.network]) { delete history[m]; continue; }
		let c = row(m);
		c.last_seen = old.last_seen;
		c.network ||= old.network; c.hostname ||= old.hostname;
		if (c.status == 'unknown' || c.status == 'offline') c.status = age <= 300 ? 'recent' : 'offline';
	}
	for (let m, c in rows) if (c.status == 'online') {
		c.last_seen = now;
		history[m] = { last_seen:now, hostname:c.hostname, network:c.network };
	}
	identify(rows, warnings);
	return { ok:true, clients:values(rows), warnings };
}

return { 'client.manager': {
	overview: { args:{}, call:function(req) {
		let warnings = [], users = {};
		try { users = profiles(); } catch (e) { push(warnings, '设备备注读取失败'); }
		try { req.reply(aggregate(sources(warnings), users, time(), warnings)); }
		catch (e) { req.reply({ ok:false, clients:[], warnings, error:`${e}` }); }
	} },
	save_profile: { args:{ mac:'', alias:'', manufacturer:'', model:'' }, call:function(req) {
		try { req.reply(save(req.args)); }
		catch (e) { req.reply({ ok:false, error:'设备备注保存失败，请检查配置文件及剩余空间' }); }
	} }
} };
