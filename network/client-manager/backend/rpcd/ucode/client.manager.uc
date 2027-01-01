// SPDX-License-Identifier: MIT
// Only explicit edits and throttled discovery state touch flash.
const fs = require('fs');
const cfg = '/etc/client-manager.json';
const histFile = '/etc/client-manager-history.json';
const oui = '/usr/share/client-manager/oui.tsv';
const categories = ['手机','平板','电脑','电视','存储','打印机','游戏机','摄像头','智能家居','网络设备','其他'];
const retention = 90 * 86400;
const maxDevices = 512;
const flushInterval = 300;

function hints() {
	try {
		let data = json(fs.readfile('/tmp/run/client-manager-dhcp.json', 65536));
		if (type(data) == 'object') return data;
	} catch (e) {}
	return {};
}

let vendors = {}, db = null, historyFailed = false;

function macaddr(s) {
	let m = lc(s || '');
	return length(m) == 17 && match(m, /^[0-9a-f][02468ace](:[0-9a-f]{2}){5}$/) && m != '00:00:00:00:00:00' ? m : null;
}

// Device history is a private, small observation index. It never stores raw
// DHCP payloads and is independent of the user-authored profile below.
function number(v) { return type(v) == 'int' || type(v) == 'double'; }
function textValue(v, max) {
	return type(v) == 'string' && length(v) <= (max || 128) && !match(v, /[\x01-\x1f\x7f]/) && index(v, chr(0)) < 0 ? v : '';
}
function invalidHistory() { throw 'invalid-history'; }
function loadHistory(warnings) {
	if (db) return db;
	if (historyFailed) return null;
	let raw = fs.readfile(histFile);
	if (raw == null || trim(raw) == '' || trim(raw) == '{}')
		return null;
	try {
		let data = json(raw);
		if (type(data) != 'object' || data.version !== 1 || !number(data.initialized) || data.initialized < 1 ||
		    type(data.devices) != 'object')
			invalidHistory();
		let clean = { version:1, initialized:data.initialized, saved_at:number(data.saved_at) ? data.saved_at : 0, devices:{} };
		for (let mac, rec in data.devices) {
			let m = macaddr(mac);
			if (!m || m != mac || type(rec) != 'object' || !number(rec.first_seen) || rec.first_seen < 1 ||
			    !number(rec.last_seen) || rec.last_seen < 0 || type(rec.acknowledged) != 'bool')
				invalidHistory();
			clean.devices[m] = {
				first_seen:rec.first_seen, last_seen:rec.last_seen, acknowledged:rec.acknowledged,
				hostname:textValue(rec.hostname, 255), ipv4:textValue(rec.ipv4, 45),
				connection:rec.connection == 'wifi' || rec.connection == 'wired' ? rec.connection : '',
				port:textValue(rec.port, 32), ssid:textValue(rec.ssid, 128), band:textValue(rec.band, 16)
			};
		}
		db = clean;
		return db;
	} catch (e) {
		historyFailed = true;
		if (warnings) push(warnings, '设备历史文件无法读取，已暂停历史写入；当前设备仍可正常查看。');
		return null;
	}
}
function saveHistory(state, now, warnings) {
	let previous = state.saved_at;
	state.saved_at = now;
	let lock = fs.open(histFile + '.lock', 'a', 0600);
	if (!lock) {
		state.saved_at = previous;
		if (warnings) push(warnings, '设备历史写入失败，当前仅临时记录。');
		return false;
	}
	let locked = lock.lock('xn');
	if (!locked) {
		lock.close();
		state.saved_at = previous;
		if (warnings) push(warnings, '设备历史正在被其他任务更新，本次未写入。');
		return false;
	}
	let ok = false, tmp = histFile + '.new';
	try {
		let data = sprintf('%J', state);
		let f = fs.open(tmp, 'w', 0600);
		if (f) {
			let n = f.write(data), closed = f.close();
			if (closed && n == length(data) && fs.rename(tmp, histFile))
				ok = true;
			else
				fs.unlink(tmp);
		}
	} catch (e) { ok = false; }
	lock.close();
	if (!ok) {
		state.saved_at = previous;
		if (warnings) push(warnings, '设备历史写入失败，当前仅临时记录。');
	}
	return ok;
}
function snapshot(c) {
	return {
		hostname:c.hostname || '', ipv4:(c.ipv4 || [])[0] || '',
		connection:c.connection == 'wifi' || c.connection == 'wired' ? c.connection : '',
		port:c.port || '', ssid:c.ssid || '', band:c.band || ''
	};
}
function updateHistory(clients, now, warnings) {
	let state = loadHistory(warnings);
	let initialized = false, urgent = false, changed = false;
	if (!state) {
		if (historyFailed) return null;
		state = db = { version:1, initialized:now, saved_at:0, devices:{} };
		initialized = urgent = true;
		for (let c in clients) {
			let observed = c.observed === true;
			state.devices[c.mac] = {
				first_seen:now, last_seen:observed ? now : 0,
				acknowledged:true, ...snapshot(c)
			};
		}
	} else {
		let cutoff = now - retention;
		for (let m, rec in state.devices) {
			if (rec.last_seen < cutoff && rec.first_seen < cutoff) {
				delete state.devices[m];
				changed = true;
			}
		}
		for (let c in clients) {
			let rec = state.devices[c.mac], live = c.status == 'online' || c.status == 'recent';
			if (!rec) {
				// Configured reservations and profiles alone never create a sighting.
				if (c.observed !== true) continue;
				state.devices[c.mac] = {
					first_seen:now, last_seen:now,
					acknowledged:false, ...snapshot(c)
				};
				urgent = changed = true;
				continue;
			}
			if (c.observed === true && live && rec.last_seen < now) {
				rec.last_seen = now;
				changed = true;
			}
			// The live inventory is more recent than a stored snapshot.
			if (c.observed === true) {
				let fresh = snapshot(c);
				for (let k, v in fresh)
					if (v !== '' && rec[k] !== v) { rec[k] = v; changed = true; }
			}
		}
	}
	let known = keys(state.devices);
	if (length(known) > maxDevices) {
		let order = sort(known, (a, b) => {
			let left = state.devices[a], right = state.devices[b];
			if (left.acknowledged != right.acknowledged) return left.acknowledged ? -1 : 1;
			return (right.last_seen || right.first_seen) - (left.last_seen || left.first_seen);
		});
		while (length(order) > maxDevices) {
			delete state.devices[order[length(order)-1]];
			pop(order);
		}
		changed = true;
	}
	if (initialized || urgent || state.saved_at == 0 || (changed && now - state.saved_at >= flushInterval))
		saveHistory(state, now, warnings);
	return state;
}
function archivedRow(mac, rec, users, now) {
	let p = users[mac] || {};
	return {
		mac, hostname:rec.hostname || '', alias:p.alias || '', manufacturer:p.manufacturer || '',
		model_override:p.model || '', category:index(categories, p.category) >= 0 ? p.category : '',
		ipv4:rec.ipv4 ? [rec.ipv4] : [], ipv6:[], status:rec.last_seen > 0 && now - rec.last_seen <= 300 ? 'recent' : (rec.last_seen > 0 ? 'offline' : 'unknown'),
		connection:rec.connection || 'unknown', port:rec.port || '', ssid:rec.ssid || '', band:rec.band || '', signal:null,
		network:'', last_seen:rec.last_seen || 0, expires:0, reserved_ip:'', traffic:null, observed:false,
		archived:true, first_seen:rec.first_seen || 0, acknowledged:rec.acknowledged === true, is_new:rec.acknowledged !== true
	};
}
function markKnown(mac, now, warnings) {
	let m = macaddr(mac);
	if (!m) return { ok:false, error:'MAC 地址无效' };
	let state = loadHistory(warnings);
	if (!state) return { ok:false, error:historyFailed ? '设备历史不可用，无法记录确认状态' : '设备历史尚未建立，请先刷新设备列表' };
	let rec = state.devices[m];
	if (!rec) return { ok:false, error:'未找到设备记录，请刷新列表后重试' };
	if (rec.acknowledged) return { ok:true, error:'' };
	rec.acknowledged = true;
	if (!saveHistory(state, now, warnings)) {
		rec.acknowledged = false;
		return { ok:false, error:'保存新设备确认状态失败，请检查存储空间后重试' };
	}
	return { ok:true, error:'' };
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
	// Empty/missing is the legacy RPC default. Only an explicit auto clears it.
	let cat = a.category ?? '';
	if (type(cat) != 'string' || (cat != '' && cat != 'auto' && index(categories, cat) < 0))
		return { ok:false, error:'不支持的设备分类' };
	p.category = cat == 'auto' ? '' : (cat || all[mac]?.category || '');
	if (p.alias || p.manufacturer || p.model || p.category) all[mac] = p;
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
	let n = replace(name, /[ _]+/g, '-');
	if (match(n, /^(iphone-?([0-9]{1,2}|se|xr?|xs)(-(pro(-max)?|plus|mini|max))?|pixel-?[0-9]{1,2}a?(-pro)?(-xl)?|galaxy-((tab-)?[sam][0-9]{1,3}|z-(fold|flip)-?[0-9])(-(ultra|plus|fe))?|redmi-(note-)?[0-9]{1,2}[ac]?(-(pro|turbo))?|oneplus-?[0-9]{1,2}r?|xiaomi-[0-9]{1,2}(-pro|-ultra)?|ipad-(pro|air|mini)(-[0-9]+)?|macbook-(air|pro)(-m[1-9])?|ps[345]|playstation-?[345]|xbox-series-[xs]|nintendo-switch(-oled|-lite)?)$/i))
		return replace(n, /-/g, ' ');
	return '';
}

function deviceType(value) {
	let n = lc(replace(trim(value), /[ _]+/g, '-'));
	if (match(n, /^(ipad|galaxy-tab|pixel-tablet|matepad|平板)(-|$)/)) return '平板';
	if (match(n, /^(iphone[0-9]*|galaxy-([sam][0-9]+|z-(fold|flip)[0-9]*)|pixel-?[0-9]+a?|redmi-(note-?)?[0-9]+[ac]?|oneplus-?[0-9]+r?|xiaomi-[0-9]+|手机)(-|$)/)) return '手机';
	if (match(n, /^(smart-?tv|android-?tv|apple-?tv|mi-?tv|bravia|电视)(-|$)/)) return '电视';
	if (match(n, /^(desktop|laptop|macbook|imac|mac-mini|thinkpad|电脑|笔记本)(-|$)/)) return '电脑';
	if (match(n, /^(nas|diskstation|synology-ds[0-9]+[a-z+]*|truenas|存储)(-|$)/)) return '存储';
	if (match(n, /^(printer|laserjet|hp-(laserjet|officejet|deskjet)|打印机)(-|$)/)) return '打印机';
	if (match(n, /^(ps[345]|playstation-?[345]|xbox|nintendo-switch|游戏机)(-|$)/)) return '游戏机';
	if (match(n, /^(ip-?cam(era)?|network-camera|webcam|tapo-c[0-9]{3}[a-z]*|摄像头)(-|$)/)) return '摄像头';
	if (match(n, /^(smart-?(plug|bulb|light|speaker|thermostat)|roborock-vacuum|yeelink-light|philips-hue|智能家居)(-|$)/)) return '智能家居';
	if (match(n, /^(router|wifi-?(router|extender)|access-point|路由器|网络设备)(-|$)/)) return '网络设备';
	return '';
}

// Cache by registered prefix, including misses. Never look up local MACs.
function lookup(path, needed, optional, warnings) {
	if (!length(needed)) return;
	let file = fs.open(path, 'r');
	if (!file && !optional) { push(warnings, '本地厂商库不可用'); return; }
	let line;
	while (file && length(needed) && (line = file.read('line'))) {
		let tab = index(line, '\t');
		if (tab < 0) continue;
		let prefix = substr(line, 0, tab);
		if (needed[prefix]) {
			vendors[prefix] = trim(substr(line, tab+1));
			delete needed[prefix];
		}
	}
	if (file) file.close();
	for (let prefix in needed) vendors[prefix] = '';
}

function identify(rows, warnings, dhcp) {
	let basic = {}, extra = {}, matches = {};
	for (let m, c in rows) {
		c.local_mac = !!(hex(substr(m, 0, 2)) & 2);
		if (c.manufacturer || c.local_mac) continue;
		let addr = uc(replace(m, /:/g, ''));
		matches[m] = [];
		for (let size in [9,7,6]) {
			let prefix = substr(addr, 0, size);
			push(matches[m], prefix);
			if (!(prefix in vendors)) {
				if (size == 6) basic[prefix] = true;
				else extra[prefix] = true;
			}
		}
	}
	lookup(oui, basic, false, warnings);
	lookup('/usr/share/client-manager/oui-extra.tsv', extra, true, warnings);
	for (let m, c in rows) {
		c.vendor = c.manufacturer;
		for (let prefix in matches[m] || []) c.vendor ||= vendors[prefix] || '';
		c.vendor_source = c.manufacturer ? 'user' : c.vendor ? 'oui' : '';
		c.model = c.model_override || candidate(c.hostname);
		c.model_source = c.model_override ? 'user' : c.model ? 'hostname' : '';
		if (c.category) {
			c.device_type = c.category;
			c.type_source = 'manual';
			continue;
		}
		c.device_type = deviceType(c.model_override);
		c.type_source = c.device_type ? 'user' : '';
		if (!c.device_type) {
			c.device_type = deviceType(c.hostname);
			if (c.device_type) c.type_source = 'hostname';
		}
		if (!c.device_type && dhcp[m]) {
			c.device_type = dhcp[m];
			c.type_source = 'dhcp';
		}
	}
}

function sample(source, id, rx, tx) {
	if (!match(rx || '', /^[0-9]+$/) || !match(tx || '', /^[0-9]+$/)) return null;
	let t = clock(true);
	return { source, id, sampled_ms:t[0]*1000 + int(t[1]/1000000), rx_bytes:rx, tx_bytes:tx };
}

function stationStats(port, dump) {
	let stations = {}, mac;
	for (let line in dump) {
		let header = match(line, /^Station\s+(\S+)\s+\(on ([^)]+)\)/);
		if (header) {
			mac = header[2] == port ? macaddr(header[1]) : null;
			if (mac) stations[mac] = {};
			continue;
		}
		let a = match(line, /^\s*(rx|tx) bytes:\s*([0-9]+)\s*$/);
		if (mac && a) stations[mac][a[1]] = a[2];
	}
	for (let m, v in stations) stations[m] = sample('station', `station:${port}:${m}`, v.rx, v.tx);
	return stations;
}

function validPort(p) {
	return !match(p, /[\x01-\x1f\x7f]/) && index(p, chr(0)) < 0 && !!match(p, /^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}$/);
}

// A port counter is an aggregate, not a measurement of one host.
function portStats(p, bridge) {
	if (!validPort(p) || !validPort(bridge)) return null;
	let dir = '/sys/class/net/' + p, path = fs.realpath(dir);
	if (!path || index(path, '/virtual/') >= 0 || !fs.stat(dir+'/device') ||
	    fs.stat(dir+'/phy80211') || fs.stat(dir+'/wireless') || !fs.stat(dir+'/brport') ||
	    fs.realpath(dir+'/master') != fs.realpath('/sys/class/net/'+bridge)) return null;
	let rx = trim(fs.readfile(dir+'/statistics/rx_bytes') || '');
	let tx = trim(fs.readfile(dir+'/statistics/tx_bytes') || '');
	return sample('port', 'port:'+p, rx, tx);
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
		push(nets, { name, dev:d, members:dev?.['bridge-members'] || [], addresses:i['ipv4-address'] || [] });
		ports[d] = name;
		for (let p in dev?.['bridge-members'] || []) ports[p] = name;
	}
	bus.disconnect();
	if (!length(nets)) push(warnings, '未发现符合条件的局域网接口');
	// iwinfo ubus is hosted by rpcd itself. Use its CLI to avoid self-deadlock.
	for (let p, name in ports) {
		if (!validPort(p) || !fs.stat('/sys/class/net/' + p + '/phy80211')) continue;
		let info = join('\n', lines('iwinfo ' + p + ' info', warnings, p));
		let freq = match(info, /\(([0-9.]+) GHz\)/)?.[1];
		wifi[p] = { name, ssid:match(info, /ESSID: "(.*)"/)?.[1] || '',
			band:!freq ? '' : +freq >= 5.925 ? '6 GHz' : +freq >= 4.9 ? '5 GHz' : +freq >= 2.4 ? '2.4 GHz' : '',
			stations:[], assocKnown:false };
		if (match(info, /Mode: Master/)) {
			let before = length(warnings);
			wifi[p].stations = lines('iwinfo ' + p + ' assoclist', warnings, p);
			wifi[p].assocKnown = length(warnings) == before;
			wifi[p].stats = stationStats(p, lines('iw dev ' + p + ' station dump', [], p));
		}
	}
	let leases = fs.readfile('/tmp/dhcp.leases');
	if (leases == null) push(warnings, 'DHCP 租约不可用');
	return { nets, hosts, wifi, portStats, hints:hints(), uptime:clock(true)[0], leases:split(leases || '', '\n'),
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
	let rows = {}, dhcp = {}, devices = {}, networks = {};
	for (let n in s.nets) { devices[n.dev] = n.name; networks[n.name] = true; }
	function row(mac, network) {
		let m = macaddr(mac);
		if (!m) return null;
		let p = users[m] || {};
		if (!rows[m]) rows[m] = { mac:m, hostname:'', alias:p.alias || '', manufacturer:p.manufacturer || '',
			category:index(categories, p.category) >= 0 ? p.category : '', model_override:p.model || '', ipv4:[], ipv6:[], status:'unknown', connection:'unknown', port:'',
			ssid:'', band:'', signal:null, network:'', last_seen:0, expires:0, reserved_ip:'', traffic:null, observed:false };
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
		else {
			push(c.ipv4, a[2]);
			// An active lease is address state, not proof the client is present.
			// No new clients from hints; require an exact, active LAN lease.
			let h = s.hints?.[c.mac];
			if (h && h.ip === a[2] && h.until > s.uptime && h.until <= s.uptime + 86400 && index(categories, h.kind) >= 0)
				dhcp[c.mac] = h.kind;
		}
	}
	for (let l in s.neigh) {
		let a = match(l, /^(\S+) dev (\S+) lladdr (\S+) .*?(REACHABLE|DELAY|PROBE|STALE)\s*$/);
		if (!a || !devices[a[2]]) continue;
		let state = a[4], c = rows[a[3]];
		// A stale cache entry may enrich a known row, but cannot make it current.
		if (!c && state == 'STALE') continue;
		c ||= row(a[3], devices[a[2]]);
		if (!c) continue;
		let list = index(a[1], ':') >= 0 ? c.ipv6 : c.ipv4;
		if (index(list, a[1]) < 0) push(list, a[1]);
		if (state == 'REACHABLE') { c.observed = true; c.status = 'online'; }
		else if (state != 'STALE') { c.observed = true; if (c.status != 'online') c.status = 'recent'; }
	}
	let members = {}, learned = {}, locations = {};
	for (let n in s.nets) for (let p in n.members || []) members[p] = n.dev;
	for (let l in s.fdb) {
		let a = match(l, /^(\S+) dev (\S+) .*?master (\S+)/);
		if (!a || !devices[a[3]] || match(l, /\b(self|permanent|static|local)\b/)) continue;
		// A bridge entry can outlive Wi-Fi association. Use it only as a fallback
		// when the association list for that radio is unavailable.
		if (s.wifi[a[2]]?.assocKnown === true) continue;
		let c = row(a[1], devices[a[3]]);
		if (!c) continue;
		c.observed = true;
		c.port = a[2];
		learned[c.port] ||= {};
		learned[c.port][c.mac] = true;
		locations[c.mac] ||= {};
		locations[c.mac][c.port] = a[3];
		c.connection = s.wifi[c.port] ? 'wifi' : 'wired';
		if (c.status != 'online') c.status = 'recent';
	}
	for (let m, loc in locations) {
		let c = rows[m], p = c.port;
		if (length(loc) == 1 && length(learned[p]) == 1 && !s.wifi[p] && members[p] == loc[p])
			c.traffic = s.portStats(p, loc[p]);
	}
	for (let port, ap in s.wifi) for (let l in ap.stations) {
		let a = match(l, /^([0-9a-f:]{17})\s+(-?[0-9]+) dBm/i);
		if (!a) continue;
		let c = row(a[1], ap.name);
		if (!c) continue;
		c.observed = true;
		c.status = 'online'; c.port = port; c.connection = 'wifi';
		c.traffic = ap.stats?.[c.mac] || null;
		c.signal = +a[2] < 0 ? +a[2] : null; c.ssid = ap.ssid; c.band = ap.band;
	}
	for (let m, c in rows) if (c.status == 'online') c.last_seen = now;
	identify(rows, warnings, dhcp);
	return { ok:true, clients:values(rows), warnings };
}

return { 'client.manager': {
	overview: { args:{}, call:function(req) {
		let warnings = [], users = {};
		try { users = profiles(); } catch (e) { push(warnings, '设备备注读取失败'); }
		try {
			let now = time(), current = aggregate(sources(warnings), users, now, warnings).clients;
			let state = updateHistory(current, now, warnings);
			let clients = current;
			if (state) {
				let ids = {}, archived = {}, filled = {};
				for (let c in current) {
					let rec = state.devices[c.mac];
					c.first_seen = rec?.first_seen || 0;
					c.last_seen = rec ? rec.last_seen : (c.last_seen || 0);
					c.acknowledged = rec ? rec.acknowledged === true : true;
					c.is_new = rec ? !rec.acknowledged : false;
					// Current means present in a live source; lease/config rows belong to history.
					c.archived = !c.observed;
					if (rec && !c.observed) {
						let touched = false;
						if (!c.hostname && rec.hostname) { c.hostname = rec.hostname; touched = true; }
						if (!length(c.ipv4) && rec.ipv4) c.ipv4 = [ rec.ipv4 ];
						if (c.connection == 'unknown' && rec.connection) c.connection = rec.connection;
						if (!c.port && rec.port) c.port = rec.port;
						if (!c.ssid && rec.ssid) c.ssid = rec.ssid;
						if (!c.band && rec.band) c.band = rec.band;
						if (c.status == 'unknown' && rec.last_seen > 0)
							c.status = now - rec.last_seen <= 300 ? 'recent' : 'offline';
						if (touched) filled[c.mac] = c;
					}
					ids[c.mac] = true;
				}
				for (let mac, rec in state.devices)
					if (!ids[mac]) archived[mac] = archivedRow(mac, rec, users, now);
				identify(archived, warnings, {});
				identify(filled, warnings, {});
				for (let mac, c in archived) push(clients, c);
			} else {
				for (let c in current) {
					c.first_seen = 0; c.acknowledged = false; c.is_new = false; c.archived = !c.observed;
				}
			}
			req.reply({
				ok:true, clients, warnings,
				history:{ enabled:state != null, retention_days:90, max_devices:512 }
			});
		}
		catch (e) { req.reply({ ok:false, clients:[], warnings, error:`${e}` }); }
	} },
	save_profile: { args:{ mac:'', alias:'', manufacturer:'', model:'', category:'' }, call:function(req) {
		try { req.reply(save(req.args)); }
		catch (e) { req.reply({ ok:false, error:'设备备注保存失败，请检查配置文件及剩余空间' }); }
	} },
	mark_known: { args:{ mac:'' }, call:function(req) {
		try { req.reply(markKnown(req.args.mac, time(), [])); }
		catch (e) { req.reply({ ok:false, error:'保存新设备确认状态失败' }); }
	} }
} };
