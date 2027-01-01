// SPDX-License-Identifier: MIT
// DHCP option 60 is self-reported. Keep only an expiring type hint, never a vendor.
const fs = require('fs');
const cache = '/tmp/run/client-manager-dhcp.json';
function hint(raw) {
	if (!raw || length(raw) > 128 || match(raw, /[\x01-\x1f\x7f]/) || index(raw, chr(0)) >= 0 || !match(raw, /^[a-zA-Z0-9 ._:+\/-]+$/)) return '';
	let v = lc(replace(trim(raw), /[ _]+/g, '-'));
	// OS and DHCP client names (MSFT, android-dhcp, dhcpcd...) are ambiguous.
	if (match(v, /^(hewlett-packard-jetdirect|hp-jetdirect|hp-(laserjet|officejet|deskjet)|brother-printer|epson-printer)(-|$)/)) return '打印机';
	if (match(v, /^(ip-?cam(era)?|network-camera|axis-network-camera)(-|$)/)) return '摄像头';
	if (match(v, /^(apple-?tv|android-?tv|smart-?tv|samsung-smart-?tv|webos-?tv)(-|$)/)) return '电视';
	if (match(v, /^(xbox|playstation-?[345]|nintendo-switch)(-|$)/)) return '游戏机';
	if (match(v, /^(smart-?(plug|light|bulb|thermostat)|philips-hue-bridge)(-|$)/)) return '智能家居';
	if (match(v, /^(wifi-router|wireless-access-point|wifi-extender)(-|$)/)) return '网络设备';
	return '';
}

function event(action, mac, ip, raw, now) {
	if (index(['add','update','remove'], action) < 0 || length(mac) != 17 || !match(mac, /^[a-f0-9][02468ace](:[a-f0-9]{2}){5}$/) ||
	    mac == '00:00:00:00:00:00' || length(iptoarr(ip)) != 4) return;
	let lock = fs.open(cache+'.lock', 'a', 0600);
	if (!lock || !lock.lock('x')) return;
	let data = {};
	try { data = json(fs.readfile(cache, 65536)); } catch (e) {}
	if (type(data) != 'object') data = {};
	for (let m, v in data) if (!(v.until > now && v.until <= now+86400)) delete data[m];
	let kind = hint(raw);
	if (action == 'remove') {
		if (data[mac]?.ip == ip) delete data[mac];
	} else if (kind) {
		if (length(data) >= 512 && !data[mac]) delete data[keys(data)[0]];
		data[mac] = { ip, kind, until:now+86400 };
	} else if (action == 'add' || raw || data[mac]?.ip != ip) delete data[mac];
	let text = sprintf('%J', data), tmp = cache+'.new';
	let f = fs.open(tmp, 'w', 0600);
	if (f) {
		let n = f.write(text), closed = f.close();
		if (!closed || n != length(text) || !fs.rename(tmp, cache)) fs.unlink(tmp);
	}
	lock.close();
}

event(getenv('ACTION'), lc(getenv('MACADDR') || ''), getenv('IPADDR') || '', getenv('DNSMASQ_VENDOR_CLASS') || '', clock(true)[0]);
