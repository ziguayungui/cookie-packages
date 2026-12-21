#!/usr/bin/ucode
// SPDX-License-Identifier: MIT
//
// wifi.manager —— Wi-Fi 管理只读业务 API（rpcd ucode 插件）
//
// 独立可复用的 Wi-Fi 管理后端包；不依赖 LuCI，也不要求固件平台。
// 首轮只提供只读方法 + 诊断探针；写入方法（rename_ssid/confirm/rollback）
// 在只读结果于真机核对通过后再加入，避免未验证的字段假设进入写路径。
//
// rpcd 约定（按 rpcd 源码 ucode.c 核对）：
//   - 脚本返回值即签名：{ '<ubus对象>': { '<方法>': { args: {...}, call: fn } } }
//   - args 的 ucode 类型决定 blobmsg 类型（boolean→int8、integer→int32/64、object→table…）
//   - 异步方法用 req.defer() 拿到 deferred 凭据，实际完成时调用 req.reply(obj)；
//     req.error(code) 只接受一个状态码参数。
//   - 依赖 ucode-mod-ubus、ucode-mod-uci、ucode-mod-fs（目标镜像已内置）

'use strict';

const fs = require('fs');
const uci = require('uci');
const digest = require('digest');
const ubus = require('ubus').connect();
const uloop = require('uloop');


const WIRELESS = 'wireless';
const WIRELESS_FILE = '/etc/config/wireless';
const PENDING_TIMEOUT = 60;
const ENCRYPTIONS = {
	'psk2': true, 'psk-mixed': true, 'sae-mixed': true, 'sae': true, 'none': true
};
const HTMODES = {
	'HT20': true, 'HT40': true, 'VHT20': true, 'VHT40': true, 'VHT80': true, 'VHT160': true,
	'HE20': true, 'HE40': true, 'HE80': true, 'HE160': true
};
const WIRELESS_MODES = { ax: true, ac: true, n: true, legacy: true };
const WIDTH_VALUES = [ 20, 40, 80, 160 ];
const MAX_AP_PER_RADIO = 16;
let radioApLimits = {};

function mode_htmode(mode, width) {
	if (mode == 'legacy')
		return width == 20 ? 'NOHT' : null;

	let prefix = mode == 'ax' ? 'HE' : mode == 'ac' ? 'VHT' : mode == 'n' ? 'HT' : null;
	return prefix ? `${prefix}${width}` : null;
}

function htmode_mode(htmode) {
	if (!htmode || htmode == 'NONE' || htmode == 'NOHT')
		return 'legacy';

	if (substr(htmode, 0, 2) == 'HE')
		return 'ax';

	if (substr(htmode, 0, 3) == 'VHT')
		return 'ac';

	if (substr(htmode, 0, 2) == 'HT')
		return 'n';

	return 'legacy';
}

function wireless_mode_label(band, mode) {
	if (band == '2g') {
		if (mode == 'ax') return '11g/n/ax';
		if (mode == 'n') return '11g/n';
		if (mode == 'ac') return '11g/n/ac';
		return '11g';
	}

	if (band == '5g') {
		if (mode == 'ax') return '11a/n/ac/ax';
		if (mode == 'ac') return '11a/n/ac';
		if (mode == 'n') return '11a/n';
		return '11a';
	}

	if (band == '6g')
		return mode == 'ax' ? '11ax' : mode;

	return mode;
}

function build_wireless_modes(band, htmodes) {
	let modes = [];
	let defs = [ [ 'ax', 'HE' ], [ 'ac', 'VHT' ], [ 'n', 'HT' ] ];

	for (let d in defs) {
		let widths = [];

		for (let w in WIDTH_VALUES)
			if (index(htmodes ?? [], `${d[1]}${w}`) >= 0)
				push(widths, w);

		if (length(widths) > 0)
			push(modes, { id: d[0], label: wireless_mode_label(band, d[0]), widths: widths });
	}

	push(modes, { id: 'legacy', label: wireless_mode_label(band, 'legacy'), widths: [ 20 ] });
	return modes;
}

function scan_result_width(item) {
	let band = item.band ?? null;
	let ht = item.ht_operation ?? {};
	let vht = item.vht_operation ?? {};
	let offset = ht.secondary_channel_offset ?? '';

	if (band == 5 || band == 6) {
		if (type(vht.channel_width) == 'int' || type(vht.channel_width) == 'double')
			return int(vht.channel_width);

		if (offset != '' && offset != 'no secondary')
			return 40;

		return 20;
	}

	if (offset != '' && offset != 'no secondary')
		return 40;

	return 20;
}

function parse_ap_interface_limit(text) {
	/*
	 * iw phy info: "valid interface combinations: * #{ AP, mesh point } <= 16,
	 * #{ managed } <= 19, total <= 19, ..."  The AP/mesh category is the
	 * limiting group for AP interfaces; total is a secondary bound.
	 */
	let best = null;
	let parts = split(text ?? '', '*');

	for (let part in parts) {
		let ap = match(part, /#\{[^}]*AP[^}]*\}\s*<=\s*([0-9]+)/);

		if (ap == null)
			continue;

		let limit = int(ap[1]);
		let total = match(part, /total\s*<=\s*([0-9]+)/);

		if (total != null && int(total[1]) < limit)
			limit = int(total[1]);

		if (limit > 0 && (best == null || limit > best))
			best = limit;
	}

	return best;
}

function read_ap_interface_limit(phy) {
	if (type(phy) != 'string' || match(phy, /^[A-Za-z0-9_.-]+$/) == null)
		return null;

	let fd = null;

	try {
		fd = fs.popen('/usr/sbin/iw phy ' + phy + ' info 2>/dev/null', 'r');

		if (fd) {
			let text = fd.read('all');
			fd.close();
			return parse_ap_interface_limit(text);
		}
	}
	catch (e) {
		try { if (fd) fd.close(); } catch (ignore) {}
	}

	return null;
}

function ap_interface_limit(radio) {
	let limit = radioApLimits[radio] ?? MAX_AP_PER_RADIO;
	return limit < MAX_AP_PER_RADIO ? limit : MAX_AP_PER_RADIO;
}

function ap_interface_count(wl, device) {
	let count = 0;

	/* Keep this helper independent of is_wifi_iface(), which is declared later. */
	for (let k in wl) {
		let sec = wl[k];

		if (type(sec) == 'object' && sec['.type'] == 'wifi-iface' && sec.device == device)
			count++;
	}

	return count;
}

function caps_has_mode(caps, id) {
	for (let m in (caps.modes ?? []))
		if (m.id == id)
			return m;

	return null;
}

let activeTask = null;
let taskSeq = 0;
let sectionSeq = 0;

// 明确允许挂接无线 AP 的 Network 白名单。首轮留空：仅依赖固定规则判定。
const NETWORK_ALLOWLIST = {};

/**
 * 异步调用 ubus。rpcd 的 ucode 插件运行在 ubus 事件循环中，不能用同步
 * ubus.call() 等待结果（会卡住处理请求）。ubus.defer() 返回 deferred
 * resource，rpcd 会等待回调里的 req.reply()。
 */
function call_async(object, method, data, cb) {
	let done = false;

	function finish(code, result, err) {
		if (done)
			return;

		done = true;
		cb(code, result, err ?? null);
	}

	try {
		let deferred = ubus.defer({
			object: object,
			method: method,
			data: data ?? {},
			cb: finish
		});

		/*
		 * ucode-mod-ubus returns null (without throwing or invoking cb) when
		 * the target object/method cannot be resolved, e.g. network.wireless
		 * on a device without a wireless subsystem.
		 */
		if (deferred == null) {
			/* 必须在当前 handler 返回后再回调，避免 req.defer 竞态 */
			uloop.timer(0, function() {
				finish(-1, null, `ubus object or method unavailable: ${object}.${method}`);
			});
		}

		return deferred;
	}
	catch (e) {
		uloop.timer(0, function() {
			finish(-1, null, `${e}`);
		});
		return null;
	}
}

function call_error(code, err) {
	if (err != null)
		return err;

	return code == 0 ? null : `ubus error ${code}`;
}

/**
 * iwinfo devices returns { devices: [ ... ] }. Accept a bare array as well
 * so the normalized output stays stable across ucode-mod-ubus versions.
 */
function iwinfo_device_list(data) {
	if (type(data) == 'array')
		return data;

	if (type(data) == 'object' && type(data.devices) == 'array')
		return data.devices;

	return [];
}

/**
 * 配置修订标识：整份 /etc/config/wireless 的 SHA-256。
 * 同一秒、等长改写也能区分；不返回文件内容或密码。
 */
function config_revision() {
	try {
		return digest.sha256_file(WIRELESS_FILE);
	}
	catch (e) {
		return null;
	}
}

function read_raw_config() {
	try {
		let s = fs.readfile(WIRELESS_FILE);
		return type(s) == 'string' ? s : null;
	}
	catch (e) {
		return null;
	}
}

function task_summary() {
	if (!activeTask)
		return null;

	let remaining = null;

	if (activeTask.deadline != null) {
		remaining = activeTask.deadline - time();
		if (remaining < 0)
			remaining = 0;
	}

	let t = {
		id: activeTask.id,
		phase: activeTask.phase,
		deadline: activeTask.deadline ?? null,
		remaining: remaining
	};

	if (activeTask.error)
		t.error = activeTask.error;

	return t;
}

/**
 * 读取 wireless 配置为 { section_name: { '.type': 'wifi-device'|'wifi-iface', ... } }
 */
function read_wireless() {
	let cursor = uci.cursor();
	let cfg = null;

	try {
		if (!cursor.load(WIRELESS))
			return {};

		cfg = cursor.get_all(WIRELESS) ?? {};
	}
	catch (e) {
		return {};
	}

	let out = {};

	for (let key in cfg) {
		let sec = cfg[key];

		if (type(sec) !== 'object' || !sec['.type'])
			continue;

		out[key] = sec;
	}

	return out;
}

/**
 * 把 network.wireless status 的异步响应归一化。字段来源见 netifd/wireless.c。
 */
function status_from_response(code, data, err) {
	if (err != null)
		return { ok: false, error: err, radios: {} };

	if (code != 0)
		return { ok: false, error: `ubus error ${code}`, radios: {} };

	if (type(data) !== 'object')
		return { ok: false, error: 'unexpected status payload', radios: {} };

	return { ok: true, radios: data };
}

/**
 * 按 section 建运行时索引：wifi-iface 的 UCI section 名是唯一可靠关联键。
 * ifname 由 netifd/驱动生成，可能随版本变化，不能作为主键。
 */
function runtime_by_section(radios) {
	let map = {};

	for (let radio_name in radios) {
		let radio = radios[radio_name];

		if (type(radio) !== 'object')
			continue;

		for (let iface in (radio.interfaces ?? [])) {
			if (type(iface) !== 'object' || !iface.section)
				continue;

			map[iface.section] = {
				radio: radio_name,
				ifname: iface.ifname ?? null,
				stations: length(iface.stations ?? []),
				radio_up: radio.up === true,
				radio_pending: radio.pending === true,
				radio_disabled: radio.disabled === true,
				radio_retry_failed: radio.retry_setup_failed === true
			};
		}
	}

	return map;
}

function radio_runtime(radios, name) {
	let radio = radios[name];

	if (type(radio) !== 'object')
		return null;

	return {
		up: radio.up === true,
		pending: radio.pending === true,
		autostart: radio.autostart === true,
		disabled: radio.disabled === true,
		retry_setup_failed: radio.retry_setup_failed === true,
		channel: radio.config?.channel ?? null,
		htmode: radio.config?.htmode ?? null,
		bss_count: length(radio.interfaces ?? [])
	};
}

function is_wifi_iface(sec) {
	return sec['.type'] === 'wifi-iface';
}

function is_wifi_device(sec) {
	return sec['.type'] === 'wifi-device';
}

/**
 * UCI 的 network 在单个值时是字符串，多个值时是数组。API 统一为数组。
 */
function network_list(value) {
	if (value == null)
		return [];

	if (type(value) == 'array')
		return value;

	return [ value ];
}

/**
 * 诊断探针可以展示原始结构，但绝不能回传密码等秘密字段。
 */
function redact_secrets(value) {
	if (type(value) == 'array')
		return map(value, v => redact_secrets(v));

	if (type(value) != 'object')
		return value;

	let out = {};

	for (let k in value) {
		if (k == 'key' || k == 'password' || k == 'passwd' || k == 'private_key')
			out[k] = '[redacted]';
		else
			out[k] = redact_secrets(value[k]);
	}

	return out;
}

/**
 * 判断 Network 是否适合挂接无线 AP：allow / deny(原因) / unknown(禁选待确认)。
 * 不做拓扑推断，不修改任何网络配置。
 */
function network_eligibility(name, sec, zone_of, wifi_users) {
	let reasons = [];
	let zone = zone_of[name] ?? null;

	if (NETWORK_ALLOWLIST[name] === true)
		return { verdict: 'allow', reasons: [ '管理白名单' ], zone: zone };

	if (name === 'wan' || name === 'wan6')
		push(reasons, 'WAN 角色接口');

	if (name == 'loopback' || sec.device == 'lo')
		push(reasons, '回环接口');

	if (zone === 'wan')
		push(reasons, '属于 wan 防火墙区域');

	let proto = sec.proto ?? null;

	if (proto && proto != 'static' && proto != 'static-v6' && proto != 'dhcp' && proto != 'none')
		push(reasons, `协议 ${proto} 不是本地二层网络`);

	if (length(reasons))
		return { verdict: 'deny', reasons: reasons, zone: zone };

	if (wifi_users[name])
		return { verdict: 'allow', reasons: [ '已被现有无线接口使用' ], zone: zone };

	if (name === 'lan')
		return { verdict: 'allow', reasons: [ 'LAN 角色接口' ], zone: zone };

	if (sec.device || sec.ifname)
		return { verdict: 'allow', reasons: [ '具备可桥接设备' ], zone: zone };

	return { verdict: 'unknown', reasons: [ '无法判定是否适合 AP 接入' ], zone: zone };
}

function read_networks(wifi_networks) {
	let cursor = uci.cursor();
	let zones = {};
	let networks = [];

	try {
		cursor.load('firewall');

		let fw = cursor.get_all('firewall') ?? {};

		for (let k in fw) {
			let sec = fw[k];

			if (type(sec) !== 'object' || sec['.type'] !== 'zone' || !sec.name)
				continue;

			/* 注意：ucode 的 for-in 对数组迭代的是值，不是下标 */
			for (let n in (sec.network ?? []))
				zones[n] = sec.name;
		}
	}
	catch (e) {
		/* 防火墙不可读时 zones 为空，判定退化为 unknown，不影响只读展示 */
	}

	try {
		cursor.load('network');

		let cfg = cursor.get_all('network') ?? {};

		for (let k in cfg) {
			let sec = cfg[k];

			if (type(sec) !== 'object' || sec['.type'] !== 'interface')
				continue;

			let name = sec['.name'] ?? k;
			let e = network_eligibility(name, sec, zones, wifi_networks);

			push(networks, {
				name: name,
				proto: sec.proto ?? null,
				device: sec.device ?? null,
				ifname: sec.ifname ?? null,
				enabled: sec.disabled !== '1',
				zone: e.zone,
				eligibility: e.verdict,
				reasons: e.reasons
			});
		}
	}
	catch (e) {
		return { ok: false, error: `${e}`, networks: [] };
	}

	return { ok: true, networks: networks };
}


function fail(code, error, extra) {
	let r = { ok: false, code: code, error: error };

	if (extra != null)
		for (let k in extra)
			r[k] = extra[k];

	return r;
}

function bool_value(value, fallback) {
	if (type(value) == 'bool')
		return value;

	/* rpcd ucode 的 Boolean 参数以 BLOBMSG_TYPE_INT8 传入，可能转为整数 */
	if (type(value) == 'int' || type(value) == 'double')
		return value != 0;

	if (type(value) == 'string') {
		if (value == '1' || value == 'true')
			return true;
		if (value == '0' || value == 'false')
			return false;
	}

	return fallback;
}

function is_ssid_valid(ssid) {
	if (type(ssid) != 'string')
		return false;

	let n = length(ssid);

	if (n < 1 || n > 32)
		return false;

	if (match(ssid, /[\n\r\t]/) != null)
		return false;

	for (let i = 0; i < n; i++) {
		let c = ord(ssid, i);

		if (c < 32 || c == 127)
			return false;
	}

	return true;
}

function is_key_valid(key) {
	return type(key) == 'string' &&
		match(key, /^[ -~]{8,63}$/) != null;
}

function current_network_users(wl) {
	let users = {};

	for (let k in wl) {
		if (!is_wifi_iface(wl[k]))
			continue;

		for (let n in network_list(wl[k].network))
			users[n] = true;
	}

	return users;
}

function network_check(name, users) {
	if (type(name) != 'string' || name == '')
		return fail('network_required', '必须选择一个现有 Network');

	let nets = read_networks(users ?? {});

	if (!nets.ok)
		return fail('network_read_failed', nets.error);

	for (let n in nets.networks) {
		if (n.name != name)
			continue;

		if (n.eligibility != 'allow')
			return fail('network_not_eligible', `Network ${name} 不允许关联 AP`, { reasons: n.reasons });

		return { ok: true, network: n };
	}

	return fail('network_not_found', `Network ${name} 不存在`);
}

function set_encryption(cursor, section, encryption, key, existing) {
	if (!ENCRYPTIONS[encryption])
		return fail('invalid_encryption', '不支持的加密方式');

	cursor.set('wireless', section, 'encryption', encryption);

	if (encryption == 'none') {
		cursor.delete('wireless', section, 'key');
		cursor.delete('wireless', section, 'ieee80211w');
		return { ok: true };
	}

	let has_existing = existing && existing.key != null && existing.key != '';

	if (key != null && key != '') {
		if (!is_key_valid(key))
			return fail('invalid_key', '密码须为 8–63 位可打印 ASCII 字符');

		cursor.set('wireless', section, 'key', key);
	}
	else if (!has_existing) {
		return fail('key_required', '该加密方式需要设置密码');
	}

	if (encryption == 'sae')
		cursor.set('wireless', section, 'ieee80211w', '2');
	else if (encryption == 'sae-mixed')
		cursor.set('wireless', section, 'ieee80211w', '1');
	else
		cursor.delete('wireless', section, 'ieee80211w');

	return { ok: true };
}

function mutate_wireless(fn) {
	let cursor = uci.cursor();

	try {
		if (!cursor.load('wireless'))
			return fail('uci_load_failed', '无法读取 wireless 配置');

		let res = fn(cursor);

		if (!res.ok)
			return res;

		if (!cursor.save('wireless') || !cursor.commit('wireless'))
			return fail('uci_commit_failed', 'UCI 写入失败');

		return res;
	}
	catch (e) {
		return fail('uci_error', `${e}`);
	}
}

function reload_network(cb) {
	call_async('network', 'reload', {}, function(code, data, err) {
		let e = call_error(code, err);
		cb(e == null, e);
	});
}

function radio_from_status(st, name) {
	if (!st.ok || type(st.radios[name]) != 'object')
		return null;

	return st.radios[name];
}

function interface_in_status(st, section) {
	if (!st.ok)
		return null;

	for (let rname in st.radios) {
		let r = st.radios[rname];

		if (type(r) != 'object')
			continue;

		for (let it in (r.interfaces ?? []))
			if (it.section == section)
				return it;
	}

	return null;
}

function verify_interface(st, section, device, enabled, ssid) {
	let r = radio_from_status(st, device);
	let it = interface_in_status(st, section);

	if (!enabled)
		return it == null && (!r || (r.pending !== true && r.retry_setup_failed !== true));

	if (!r || r.pending === true || r.retry_setup_failed === true || !r.up || it == null)
		return false;

	let cur = it.config?.ssid;

	if (type(cur) == 'array')
		cur = cur[0] ?? '';

	return ssid == null || cur == ssid;
}

function verify_radio(st, name, disabled, channel, htmode) {
	let r = radio_from_status(st, name);

	if (disabled)
		return !r || (r.up !== true && r.pending !== true && r.retry_setup_failed !== true);

	if (!r || r.pending === true || r.retry_setup_failed === true || r.up !== true)
		return false;

	if (channel != null && channel != 'auto' && `${r.config?.channel ?? ''}` != `${channel}`)
		return false;

	if (channel == 'auto' && `${r.config?.channel ?? ''}` != 'auto' && `${r.config?.channel ?? ''}` != '0')
		return false;

	if (htmode != null) {
		let actual = r.config?.htmode ?? null;

		if (htmode == 'NOHT') {
			if (actual != null && actual != '' && actual != 'NONE' && actual != 'NOHT')
				return false;
		}
		else if (actual != htmode)
			return false;
	}

	return true;
}

function verify_stable(st) {
	if (!st.ok)
		return false;

	for (let name in st.radios) {
		let r = st.radios[name];

		if (type(r) != 'object')
			continue;

		if (r.pending === true || r.retry_setup_failed === true)
			return false;
	}

	return true;
}

function poll_verify(verify, remaining, interval, cb) {
	call_async('network.wireless', 'status', {}, function(code, data, err) {
		let st = status_from_response(code, data, err);
		let matched = false;

		try {
			matched = st.ok && verify(st) === true;
		}
		catch (e) {
			matched = false;
		}

		if (matched) {
			cb({ ok: true, state: st });
			return;
		}

		if (remaining <= 1) {
			cb({ ok: false, error: st.ok ? '运行状态未达到预期' : st.error });
			return;
		}

		uloop.timer(interval, function() {
			poll_verify(verify, remaining - 1, interval, cb);
		});
	});
}

function restore_original(task, cb) {
	let cur = config_revision();

	if (cur != task.written_revision) {
		cb(fail('conflict', '事务期间配置被外部修改，已停止自动恢复', { current_revision: cur }));
		return;
	}

	let written = null;

	try {
		written = fs.writefile(WIRELESS_FILE, task.original);
	}
	catch (e) {
		cb(fail('restore_failed', `${e}`));
		return;
	}

	if (written == null) {
		cb(fail('restore_failed', '无法写入 wireless 配置快照'));
		return;
	}

	if (config_revision() != task.original_revision) {
		cb(fail('restore_failed', '恢复后的配置校验不一致', { current_revision: config_revision() }));
		return;
	}

	reload_network(function(ok, err) {
		if (!ok) {
			cb(fail('restore_reload_failed', `配置已恢复但 network reload 失败：${err}`));
			return;
		}

		poll_verify(verify_stable, 30, 250, function(v) {
			if (!v.ok) {
				cb(fail('restore_verify_failed', `恢复后运行状态不稳定：${v.error}`));
				return;
			}

			cb({ ok: true, rolled_back: true, revision: task.original_revision });
		});
	});
}

function rollback_after_failure(task, error, cb) {
	task.timer = null;
	task.phase = 'rolling_back';

	restore_original(task, function(r) {
		if (r.ok) {
			activeTask = null;
			cb(fail('apply_failed', error, { rolled_back: true, revision: r.revision }));
		}
		else {
			task.phase = 'recovery_failed';
			task.error = r.error;
			cb(fail('apply_failed', error, {
				rolled_back: false,
				recovery_phase: task.phase,
				rollback_error: r.error,
				current_revision: config_revision()
			}));
		}
	});
}

function timed_rollback(taskId) {
	let task = activeTask;

	if (!task || task.id != taskId || task.phase != 'pending_confirm')
		return;

	task.timer = null;
	task.phase = 'rolling_back';

	restore_original(task, function(r) {
		if (r.ok) {
			activeTask = null;
		}
		else {
			task.phase = 'conflict';
			task.error = r.error;
		}
	});
}

function radio_interface_name(st, radio) {
	let r = radio_from_status(st, radio);

	if (!r)
		return null;

	for (let it in (r.interfaces ?? []))
		if (it.ifname)
			return it.ifname;

	return null;
}

function radio_iwinfo_async(radio, cb) {
	call_async('network.wireless', 'status', {}, function(sc, sd, se) {
		try {
			let st = status_from_response(sc, sd, se);
			let ifname = st.ok ? radio_interface_name(st, radio) : null;

			if (!ifname) {
				cb(fail('radio_inactive', 'Radio 当前没有可用的运行接口'));
				return;
			}

			call_async('iwinfo', 'info', { device: ifname }, function(ic, info, ie) {
				if (ic != 0 || type(info) != 'object') {
					cb(fail('iwinfo_failed', call_error(ic, ie) ?? '无法读取驱动运行状态'));
					return;
				}

				cb({ ok: true, info: redact_secrets(info), ifname: ifname });
			});
		}
		catch (e) {
			cb(fail('iwinfo_failed', `${e}`));
		}
	});
}

function hostapd_status_async(ifname, cb) {
	call_async('hostapd.' + ifname, 'get_status', {}, function(code, data, err) {
		let detail = call_error(code, err);
		let state = type(data) == 'object' ? data.status : null;

		if (detail == null && state != 'ENABLED')
			detail = `AP 状态为 ${state ?? '未知'}`;

		if (detail != null || type(data) != 'object') {
			cb(fail('ap_not_enabled', `AP 未进入 ENABLED 状态：${detail ?? 'hostapd 不可用'}`));
			return;
		}

		cb({ ok: true, data: data });
	});
}

function poll_hostapd_enabled(ifname, remaining, interval, cb) {
	hostapd_status_async(ifname, function(res) {
		if (res.ok) {
			cb({ ok: true });
			return;
		}

		if (remaining <= 1) {
			cb(res);
			return;
		}

		uloop.timer(interval, function() {
			poll_hostapd_enabled(ifname, remaining - 1, interval, cb);
		});
	});
}

function poll_info_verify(radio, predicate, remaining, interval, cb) {
	radio_iwinfo_async(radio, function(res) {
		let matched = false;

		if (res.ok) {
			try {
				matched = predicate(res.info) === true;
			}
			catch (e) {
				matched = false;
			}
		}

		if (matched) {
			cb({ ok: true });
			return;
		}

		if (remaining <= 1) {
			cb({ ok: false, error: res.ok ? '驱动运行状态未达到请求值' : res.error });
			return;
		}

		uloop.timer(interval, function() {
			poll_info_verify(radio, predicate, remaining - 1, interval, cb);
		});
	});
}

function run_mutation(req, base_revision, mutate, existingTicket) {
	if (activeTask) {
		req.reply(fail('busy', '已有配置任务正在执行', { task: task_summary() }));
		return null;
	}

	let original = read_raw_config();
	let current = config_revision();

	if (original == null || current == null) {
		req.reply(fail('config_unavailable', '无法读取 /etc/config/wireless'));
		return null;
	}

	if (type(base_revision) != 'string' || base_revision == '') {
		req.reply(fail('revision_required', '缺少 base_revision'));
		return null;
	}

	if (base_revision != current) {
		req.reply(fail('conflict', '配置已被其他入口修改，请重新载入', { current_revision: current }));
		return null;
	}

	let m = mutate(current);

	if (!m.ok) {
		req.reply(m);
		return null;
	}

	let written = config_revision();

	if (written == null || written == current) {
		req.reply(fail('no_change', '配置未发生变化'));
		return null;
	}

	let task = {
		id: sprintf('%d-%d', time(), ++taskSeq),
		phase: 'applying',
		original: original,
		original_revision: current,
		written_revision: written,
		deadline: null,
		timer: null,
		verify: m.verify,
		post_verify: m.post_verify ?? null,
		result: m.result ?? {}
	};
	activeTask = task;

	let ticket = existingTicket ?? req.defer();

	reload_network(function(ok, err) {
		if (!ok) {
			rollback_after_failure(task, `network reload 失败：${err}`, function(res) {
				req.reply(res);
			});
			return;
		}

		poll_verify(task.verify, 40, 300, function(v) {
			if (!v.ok) {
				rollback_after_failure(task, `无线运行状态验证失败：${v.error}`, function(res) {
					req.reply(res);
				});
				return;
			}

			function succeed() {
				task.phase = 'pending_confirm';
				task.deadline = time() + PENDING_TIMEOUT;
				task.timer = uloop.timer(PENDING_TIMEOUT * 1000, function() {
					timed_rollback(task.id);
				});

				req.reply({
					ok: true,
					status: 'pending_confirm',
					task: task.id,
					timeout: PENDING_TIMEOUT,
					deadline: task.deadline,
					revision: task.written_revision,
					result: task.result
				});
			}

			if (!task.post_verify) {
				succeed();
				return;
			}

			let post = task.post_verify;
			post(v.state, function(pv) {
				if (!pv.ok) {
					rollback_after_failure(task, `驱动运行状态验证失败：${pv.error}`, function(res) {
						req.reply(res);
					});
					return;
				}

				succeed();
			});
		});
	});

	return ticket;
}

function is_dfs_channel(band, channel) {
	return band == 5 && ((channel >= 52 && channel <= 64) || (channel >= 100 && channel <= 144));
}

function hash_flag(flags, name) {
	for (let f in (flags ?? []))
		if (f == name)
			return true;

	return false;
}

function htmode_width(mode) {
	if (!mode)
		return 20;

	if (index(mode, '160') >= 0) return 160;
	if (index(mode, '80') >= 0) return 80;
	if (index(mode, '40') >= 0) return 40;
	return 20;
}

function channel_supports_htmode(ch, htmode) {
	let width = htmode_width(htmode);

	if (width == 40)
		return !(hash_flag(ch.flags, 'no_ht40+') && hash_flag(ch.flags, 'no_ht40-'));

	if (width == 80)
		return !hash_flag(ch.flags, 'no_80mhz');

	if (width == 160)
		return !hash_flag(ch.flags, 'no_160mhz');

	return true;
}

function find_cap_channel(channels, channel) {
	for (let ch in (channels ?? []))
		if (ch.channel == channel)
			return ch;

	return null;
}

function capabilities_async(radio, cb) {
	let wl = read_wireless();
	let band = wl[radio]?.band ?? null;
	let detectedApLimit = null;
	call_async('network.wireless', 'status', {}, function(sc, sd, se) {
		let st = status_from_response(sc, sd, se);
		let ifname = st.ok ? radio_interface_name(st, radio) : null;

		if (!ifname) {
			cb(fail('radio_inactive', 'Radio 当前没有运行中的接口，无法读取驱动能力'));
			return;
		}

		call_async('iwinfo', 'info', { device: ifname }, function(ic, info, ie) {
			if (ic != 0 || type(info) != 'object') {
				cb(fail('iwinfo_failed', call_error(ic, ie) ?? '无法读取 iwinfo 信息'));
				return;
			}

			detectedApLimit = read_ap_interface_limit(info.phy);

			if (detectedApLimit != null)
				radioApLimits[radio] = detectedApLimit < MAX_AP_PER_RADIO ? detectedApLimit : MAX_AP_PER_RADIO;

			call_async('iwinfo', 'freqlist', { device: ifname }, function(fc, fl, fe) {
				let channels = [];

				if (fc == 0 && type(fl) == 'object' && type(fl.results) == 'array') {
					for (let f in fl.results)
						push(channels, {
							channel: f.channel,
							mhz: f.mhz,
							band: f.band,
							restricted: f.restricted === true,
							active: f.active === true,
							dfs: is_dfs_channel(f.band, f.channel),
							flags: f.flags ?? []
						});
				}

				call_async('iwinfo', 'txpowerlist', { device: ifname }, function(tc, tl, te) {
					let txpowers = [];

					if (tc == 0 && type(tl) == 'object' && type(tl.results) == 'array') {
						for (let item in tl.results)
							if (type(item.dbm) == 'int' || type(item.dbm) == 'double')
								push(txpowers, item.dbm);
					}

					call_async('iwinfo', 'countrylist', { device: ifname }, function(cc, cl, ce) {
						let countries = [];
						let country_names = {};

						if (cc == 0 && type(cl) == 'object' && type(cl.results) == 'array') {
							for (let item in cl.results) {
								let code = item.code ?? item.iso3166 ?? null;
								if (type(code) == 'string') {
									push(countries, code);
									let name = item.country ?? item.name ?? null;
									if (type(name) == 'string' && name != '')
										country_names[code] = name;
								}
							}
						}

						cb({
							ok: true,
							radio: radio,
							band: band,
							ifname: ifname,
							revision: config_revision(),
							info: redact_secrets(info),
							htmodes: info.htmodes ?? [],
							hwmodes: info.hwmodes ?? [],
							modes: build_wireless_modes(band, info.htmodes ?? []),
							channels: channels,
							txpowers: txpowers,
							countries: countries,
							country_names: country_names,
							max_ap_interfaces: detectedApLimit != null ? (detectedApLimit < MAX_AP_PER_RADIO ? detectedApLimit : MAX_AP_PER_RADIO) : MAX_AP_PER_RADIO,
							driver_max_ap_interfaces: detectedApLimit,
							max_ap_interfaces_source: detectedApLimit != null ? 'driver' : 'fallback',
							freqlist_error: call_error(fc, fe),
							txpowerlist_error: call_error(tc, te),
							countrylist_error: call_error(cc, ce)
						});
					});
				});
			});
		});
	});
}

const methods = {
	/* 诊断：把原始输出交给真机核对，用于验证字段假设；只读 */
	_probe: {
		args: {},
		call: function(req) {
			let wl = read_wireless();
			let ifaces = [];

			for (let k in wl)
				if (is_wifi_iface(wl[k]))
					push(ifaces, k);

			let base = {
				revision: config_revision(),
				uci_wireless_sections: map(keys(wl), k => `${k}:${wl[k]['.type']}`),
				wifi_iface_sections: ifaces
			};
			let ticket = req.defer();

			call_async('network.wireless', 'status', {}, function(sc, sd, se) {
				base.wireless_status = {
					code: sc,
					data: redact_secrets(sd ?? null),
					error: call_error(sc, se)
				};

				call_async('iwinfo', 'devices', {}, function(ic, id, ie) {
					base.iwinfo_devices = {
						code: ic,
						data: id ?? null,
						error: call_error(ic, ie)
					};
					req.reply(base);
				});
			});

			return ticket;
		}
	},

	/* Radio 列表 */
	radios: {
		args: {},
		call: function(req) {
			let wl = read_wireless();
			let ticket = req.defer();

			call_async('network.wireless', 'status', {}, function(sc, sd, se) {
				let st = status_from_response(sc, sd, se);

				call_async('iwinfo', 'devices', {}, function(ic, id, ie) {
					let list = [];

					for (let name in wl) {
						let sec = wl[name];

						if (!is_wifi_device(sec))
							continue;

						let ifaces = [];

						for (let k in wl) {
							if (is_wifi_iface(wl[k]) && wl[k].device === name)
								push(ifaces, {
									section: k,
									ssid: wl[k].ssid ?? null,
									disabled: wl[k].disabled === '1'
								});
						}

						push(list, {
							name: name,
							band: sec.band ?? sec.hwmode ?? null,
							channel: sec.channel ?? null,
							htmode: sec.htmode ?? null,
							mode: htmode_mode(sec.htmode ?? null),
							width: htmode_width(sec.htmode ?? null),
							country: sec.country ?? null,
							txpower: sec.txpower ?? null,
							disabled: sec.disabled === '1',
							interfaces: ifaces,
							runtime: st.ok ? radio_runtime(st.radios, name) : null
						});
					}

					req.reply({
						revision: config_revision(),
						task: task_summary(),
						status_ok: st.ok,
						status_error: st.ok ? null : st.error,
						iwinfo_devices: ic == 0 ? iwinfo_device_list(id) : [],
						iwinfo_error: call_error(ic, ie),
						radios: list
					});
				});
			});

			return ticket;
		}
	},

	/* Wi-Fi Interface 列表：配置 + 运行时 + Network 可判定性 */
	interfaces: {
		args: {},
		call: function(req) {
			let wl = read_wireless();
			let ticket = req.defer();

			call_async('network.wireless', 'status', {}, function(sc, sd, se) {
				let st = status_from_response(sc, sd, se);
				let rt = st.ok ? runtime_by_section(st.radios) : {};
				let list = [];
				let users = {};

				for (let k in wl) {
					let sec = wl[k];

					if (!is_wifi_iface(sec))
						continue;

					let networks = network_list(sec.network);

					for (let n in networks)
						users[n] = true;

					push(list, {
						section: k,
						ssid: sec.ssid ?? null,
						device: sec.device ?? null,
						mode: sec.mode ?? null,
						network: networks,
						encryption: sec.encryption ?? null,
						hidden: sec.hidden === '1',
						disabled: sec.disabled === '1',
						key_present: (sec.key != null && sec.key !== ''),
						runtime: rt[k] ?? null
					});
				}

				let nets = read_networks(users);

				req.reply({
					revision: config_revision(),
					task: task_summary(),
					status_ok: st.ok,
					status_error: st.ok ? null : st.error,
					interfaces: list,
					networks: nets.networks,
					networks_ok: nets.ok,
					networks_error: nets.ok ? null : nets.error
				});
			});

			return ticket;
		}
	},

	/* Network 列表与可关联性（只读 UCI，不依赖 ubus） */
	networks: {
		args: {},
		call: function(req) {
			let wl = read_wireless();
			let users = {};

			for (let k in wl) {
				if (!is_wifi_iface(wl[k]))
					continue;

				for (let n in network_list(wl[k].network))
					users[n] = true;
			}

			let nets = read_networks(users);

			if (!nets.ok) {
				req.reply({ ok: false, error: `network config unavailable: ${nets.error}`, networks: [], task: task_summary() });
				return;
			}

			req.reply({ ok: true, networks: nets.networks, task: task_summary() });
		}
	},

	/* 运行状态汇总 */
	status: {
		args: {},
		call: function(req) {
			let ticket = req.defer();

			call_async('network.wireless', 'status', {}, function(sc, sd, se) {
				let st = status_from_response(sc, sd, se);
				let revision = config_revision();

				if (!st.ok) {
					req.reply({ ok: false, error: `wireless status unavailable: ${st.error}`, revision: revision, radios: [], task: task_summary() });
					return;
				}

				let radios = [];

				for (let name in st.radios) {
					let r = st.radios[name];

					if (type(r) !== 'object')
						continue;

					push(radios, {
						name: name,
						up: r.up === true,
						pending: r.pending === true,
						disabled: r.disabled === true,
						retry_setup_failed: r.retry_setup_failed === true,
						interfaces: map(r.interfaces ?? [], it => {
							return {
								section: it.section ?? null,
								ifname: it.ifname ?? null,
								stations: length(it.stations ?? [])
							};
						})
					});
				}

				req.reply({ ok: true, revision: revision, radios: radios, task: task_summary() });
			});

			return ticket;
		}
	},

	/* Radio 驱动能力查询（iwinfo info + freqlist） */
	capabilities: {
		args: { radio: '' },
		call: function(req) {
			let wl = read_wireless();
			let name = req.args.radio;

			if (type(name) != 'string' || !is_wifi_device(wl[name] ?? {})) {
				req.reply(fail('radio_not_found', 'Radio 不存在'));
				return;
			}

			let ticket = req.defer();

			capabilities_async(name, function(res) {
				res.revision = config_revision();
				res.task = task_summary();
				req.reply(res);
			});

			return ticket;
		}
	},

	/* 扫描周边 Wi-Fi，返回归一化结果供信道选择/优化 */
	scan_nearby: {
		args: { radio: '' },
		call: function(req) {
			let a = req.args;
			let wl = read_wireless();

			if (type(a.radio) != 'string' || !is_wifi_device(wl[a.radio] ?? {})) {
				req.reply(fail('radio_not_found', 'Radio 不存在'));
				return null;
			}

			if (activeTask) {
				req.reply(fail('busy', '已有配置任务正在执行', { task: task_summary() }));
				return null;
			}

			let ticket = req.defer();

			call_async('network.wireless', 'status', {}, function(sc, sd, se) {
				let st = status_from_response(sc, sd, se);
				let ifname = st.ok ? radio_interface_name(st, a.radio) : null;

				if (!ifname) {
					req.reply(fail('radio_inactive', st.ok ? 'Radio 当前没有可用的运行接口' : '无法读取无线运行状态'));
					return;
				}

				call_async('iwinfo', 'scan', { device: ifname }, function(ic, data, ie) {
					if (ic != 0 || type(data) != 'object' || type(data.results) != 'array') {
						req.reply(fail('scan_failed', call_error(ic, ie) ?? '无法扫描周边 Wi-Fi'));
						return;
					}

					let results = [];
					let channel_counts = {};

					for (let item in data.results) {
						if (type(item) != 'object')
							continue;

						let entry = {
							ssid: item.ssid ?? '',
							bssid: item.bssid ?? null,
							band: item.band ?? null,
							channel: item.channel ?? null,
							mhz: item.mhz ?? null,
							signal: item.signal ?? null,
							quality: item.quality ?? null,
							width: scan_result_width(item)
						};
						push(results, entry);

						if (entry.channel != null) {
							let key = `${entry.channel}`;
							channel_counts[key] = (channel_counts[key] ?? 0) + 1;
						}
					}

					req.reply({
						ok: true,
						radio: a.radio,
						ifname: ifname,
						scanned_at: time(),
						results: results,
						channel_counts: channel_counts,
						task: task_summary()
					});
				});
			});

			return ticket;
		}
	},

	/* 修改 Radio：工作模式、信道（含 auto）、通信宽度、启停、可选功率/国家码 */
	set_radio: {
		args: { name: '', base_revision: '', channel: 0, htmode: '', mode: '', width: 0, disabled: true, txpower: 0, country: '' },
		call: function(req) {
			let a = req.args;
			let wl = read_wireless();
			let sec = wl[a.name] ?? null;

			if (type(a.name) != 'string' || !sec || !is_wifi_device(sec)) {
				req.reply(fail('radio_not_found', 'Radio 不存在'));
				return null;
			}

			let channel = null;

			if (a.channel != null) {
				let ch = int(a.channel);

				if (ch == 0 || (type(a.channel) == 'string' && a.channel == 'auto'))
					channel = 'auto';
				else if (ch != ch || ch < 1 || ch > 196) {
					req.reply(fail('invalid_channel', '信道必须为 0（自动）或 1–196 之间的整数'));
					return null;
				}
				else
					channel = ch;
			}

			let htmode = null;
			let mode = null;
			let width = null;
			let hasHtmode = a.htmode != null && a.htmode != '';
			let hasMode = a.mode != null && a.mode != '';
			let hasWidth = a.width != null && a.width != '';

			if (hasHtmode && (hasMode || hasWidth)) {
				req.reply(fail('conflicting_radio_mode_args', 'htmode 与 mode/width 不能同时提交'));
				return null;
			}

			if (hasMode || hasWidth) {
				if (!hasMode || !hasWidth) {
					req.reply(fail('invalid_radio_mode_width', 'mode 与 width 必须同时提供'));
					return null;
				}

				if (type(a.mode) != 'string' || !WIRELESS_MODES[a.mode]) {
					req.reply(fail('invalid_mode', '无线模式须为 ax、ac、n 或 legacy'));
					return null;
				}

				let w = int(a.width);

				if (index(WIDTH_VALUES, w) < 0) {
					req.reply(fail('invalid_width', '通信宽度必须为 20、40、80 或 160 MHz'));
					return null;
				}

				let derived = mode_htmode(a.mode, w);

				if (!derived) {
					req.reply(fail('invalid_mode_width', '当前无线模式不支持该通信宽度'));
					return null;
				}

				mode = a.mode;
				width = w;
				htmode = derived;
			}
			else if (hasHtmode) {
				if (!HTMODES[a.htmode]) {
					req.reply(fail('invalid_htmode', '不支持的带宽模式'));
					return null;
				}

				htmode = a.htmode;
				mode = htmode_mode(a.htmode);
				width = htmode_width(a.htmode);
			}

			let disabled = null;

			if (a.disabled != null) {
				disabled = bool_value(a.disabled, null);

				if (disabled == null) {
					req.reply(fail('invalid_disabled', 'disabled 必须为布尔值'));
					return null;
				}
			}

			let txpower = null;

			if (a.txpower != null && a.txpower != '') {
				let tp = int(a.txpower);

				if (tp < 0 || tp > 30) {
					req.reply(fail('invalid_txpower', '发射功率必须在 0–30 dBm 之间'));
					return null;
				}

				txpower = tp;
			}

			let country = null;

			if (a.country != null && a.country != '') {
				if (match(a.country, /^[A-Z0-9]{2}$/) == null) {
					req.reply(fail('invalid_country', '国家码须为两位大写字母或 00'));
					return null;
				}

				country = a.country;

				if (country == '00') {
					if (sec.country == null)
						country = null;
					else {
						req.reply(fail('invalid_country_for_radio', '00 仅为驱动默认值，不能显式设置；请选择具体国家/地区'));
						return null;
					}
				}
			}

			if (channel == null && htmode == null && disabled == null && txpower == null && country == null) {
				req.reply(fail('no_fields', '没有可修改的 Radio 字段'));
				return null;
			}

			let effDisabled = disabled != null ? disabled : (sec.disabled == '1');
			let channelChanged = channel != null && `${channel}` != `${sec.channel ?? ''}`;
			let htmodeChanged = htmode != null && ((htmode == 'NOHT' ? null : htmode) ?? '') != (sec.htmode ?? '');
			let txpowerChanged = txpower != null && `${txpower}` != `${sec.txpower ?? ''}`;
			let countryChanged = country != null && country != (sec.country ?? '00');
			let verifyHostapd = channelChanged || htmodeChanged || countryChanged;

			function applyRadio(current) {
				return mutate_wireless(function(cursor) {
					if (channel != null)
						cursor.set('wireless', a.name, 'channel', `${channel}`);

					if (htmode != null) {
						if (htmode == 'NOHT')
							cursor.delete('wireless', a.name, 'htmode');
						else
							cursor.set('wireless', a.name, 'htmode', htmode);
					}

					if (disabled != null)
						cursor.set('wireless', a.name, 'disabled', disabled ? '1' : '0');

					if (txpower != null)
						cursor.set('wireless', a.name, 'txpower', `${txpower}`);

					if (country != null)
						cursor.set('wireless', a.name, 'country', country);

					return {
						ok: true,
						result: {
							radio: a.name,
							channel: channel,
							htmode: htmode == 'NOHT' ? null : htmode,
							mode: mode,
							width: width,
							disabled: disabled,
							txpower: txpower,
							country: country
						},
						verify: function(st) {
							return verify_radio(st, a.name, effDisabled, channel, htmode);
						},
						post_verify: function(st, cb) {
							if (effDisabled || (!channelChanged && !htmodeChanged && !txpowerChanged && !countryChanged)) {
								cb({ ok: true });
								return;
							}

							poll_info_verify(a.name, function(info) {
								if (channelChanged) {
									if (channel == 'auto') {
										if (int(info.channel ?? 0) < 1)
											return false;
									}
									else if (int(info.channel ?? 0) != channel)
										return false;
								}

								if (txpowerChanged && int(info.txpower ?? -1) != txpower)
									return false;

								if (countryChanged && info.country != country)
									return false;

								return true;
							}, 30, 300, function(pv) {
								if (!pv.ok) {
									cb(pv);
									return;
								}

								if (!verifyHostapd) {
									cb({ ok: true });
									return;
								}

								let ifname = radio_interface_name(st, a.name);

								if (!ifname) {
									cb(fail('ap_not_enabled', 'Radio 当前没有可用的 AP 接口'));
									return;
								}

								poll_hostapd_enabled(ifname, 30, 300, cb);
							});
						}
					};
				});
			}

			let needsCaps = channelChanged || htmodeChanged || txpowerChanged || countryChanged;

			if (!needsCaps)
				return run_mutation(req, a.base_revision, applyRadio);

			let ticket = req.defer();

			capabilities_async(a.name, function(caps) {
				if (!caps.ok) {
					req.reply(fail('capabilities_unavailable', caps.error ?? '无法读取 Radio 驱动能力'));
					return;
				}

				if (mode != null) {
					let capMode = caps_has_mode(caps, mode);

					if (!capMode) {
						req.reply(fail('invalid_mode_for_radio', `无线模式 ${mode} 不被当前 Radio 支持`));
						return;
					}

					if (index(capMode.widths, width) < 0) {
						req.reply(fail('invalid_width_for_radio', `无线模式 ${capMode.label} 不支持 ${width} MHz 通信宽度`));
						return;
					}
				}

				if (channel != null || htmode != null) {
					if (channel != null && channel != 'auto') {
						let effChannel = channel ?? int(caps.info?.channel ?? sec.channel ?? 0);
						let effMode = htmode ?? sec.htmode ?? caps.info?.htmode ?? null;
						let capCh = find_cap_channel(caps.channels, effChannel);

						if (!capCh) {
							req.reply(fail('invalid_channel_for_radio', `信道 ${effChannel} 不在该 Radio 支持列表中`));
							return;
						}

						if (capCh.restricted) {
							req.reply(fail('channel_not_allowed', `信道 ${effChannel} 在当前地区码下受限`));
							return;
						}

						if (htmode != null) {
							if (htmode == 'NOHT') {
								if (!caps_has_mode(caps, 'legacy')) {
									req.reply(fail('invalid_htmode_for_radio', '该 Radio 不支持传统 11g/11a 模式'));
									return;
								}
							}
							else if (index(caps.htmodes, htmode) < 0) {
								req.reply(fail('invalid_htmode_for_radio', `${htmode} 不在该 Radio 支持的带宽模式中`));
								return;
							}
						}

						if (effMode != null && !channel_supports_htmode(capCh, effMode)) {
							req.reply(fail('invalid_channel_combination', `信道 ${effChannel} 不支持 ${effMode}`));
							return;
						}
					}
					else if (htmode != null) {
						if (htmode == 'NOHT') {
							if (!caps_has_mode(caps, 'legacy')) {
								req.reply(fail('invalid_htmode_for_radio', '该 Radio 不支持传统 11g/11a 模式'));
								return;
							}
						}
						else if (index(caps.htmodes, htmode) < 0) {
							req.reply(fail('invalid_htmode_for_radio', `${htmode} 不在该 Radio 支持的带宽模式中`));
							return;
						}
					}
				}

				if (txpower != null && index(caps.txpowers, txpower) < 0) {
					req.reply(fail('invalid_txpower_for_radio', `发射功率 ${txpower} dBm 不在该 Radio 支持列表中`));
					return;
				}

				if (country != null && index(caps.countries, country) < 0) {
					req.reply(fail('invalid_country_for_radio', `国家码 ${country} 不被当前驱动接受`));
					return;
				}

				/* 将写入事务放到下一个事件循环，避免过深的嵌套 ubus 回调 */
				uloop.timer(0, function() {
					run_mutation(req, a.base_revision, applyRadio, ticket);
				});
			});

			return ticket;
		}
	},

	/* 新建 AP Wi-Fi Interface */
	create_interface: {
		args: { base_revision: '', device: '', ssid: '', network: '', encryption: '', key: '', hidden: true, disabled: true },
		call: function(req) {
			let a = req.args;
			let wl = read_wireless();

			if (type(a.device) != 'string' || !is_wifi_device(wl[a.device] ?? {})) {
				req.reply(fail('radio_not_found', '所属 Radio 不存在'));
				return null;
			}

			if (!is_ssid_valid(a.ssid)) {
				req.reply(fail('invalid_ssid', 'SSID 须为 1–32 字节，且不能包含控制字符'));
				return null;
			}

			if (!ENCRYPTIONS[a.encryption]) {
				req.reply(fail('invalid_encryption', '不支持的加密方式'));
				return null;
			}

			if (a.encryption != 'none' && !is_key_valid(a.key)) {
				req.reply(fail('invalid_key', '密码须为 8–63 位可打印 ASCII 字符'));
				return null;
			}

			let net = network_check(a.network, current_network_users(wl));

			if (!net.ok) {
				req.reply(net);
				return null;
			}

			let hidden = bool_value(a.hidden, false) === true;
			let disabled = bool_value(a.disabled, false) === true;

			if (!disabled && wl[a.device]?.disabled == '1') {
				req.reply(fail('radio_disabled', '所属 Radio 当前已禁用，请先启用 Radio 或创建禁用状态的接口'));
				return null;
			}

			let apLimit = ap_interface_limit(a.device);
			let ap_count = ap_interface_count(wl, a.device);

			if (ap_count >= apLimit) {
				req.reply(fail('interface_limit', `Radio ${a.device} 最多配置 ${apLimit} 个 Wi-Fi Interface`));
				return null;
			}

			return run_mutation(req, a.base_revision, function(current) {
				let created = null;

				return mutate_wireless(function(cursor) {
					/* 使用命名 section，避免匿名 UCI 节编号随增删变化 */
					let sid = null;

					while (sid == null) {
						let candidate = sprintf('wm_%d_%d', time(), ++sectionSeq);

						if (cursor.get('wireless', candidate) == null)
							sid = candidate;
					}

					if (!cursor.set('wireless', sid, 'wifi-iface'))
						return fail('uci_add_failed', '无法创建 wifi-iface');

					cursor.set('wireless', sid, 'device', a.device);
					cursor.set('wireless', sid, 'mode', 'ap');
					cursor.set('wireless', sid, 'ssid', a.ssid);
					cursor.set('wireless', sid, 'network', a.network);
					cursor.set('wireless', sid, 'hidden', hidden ? '1' : '0');
					cursor.set('wireless', sid, 'disabled', disabled ? '1' : '0');

					let er = set_encryption(cursor, sid, a.encryption, a.key, null);

					if (!er.ok)
						return er;

					created = sid;

					return {
						ok: true,
						result: { section: sid, device: a.device, ssid: a.ssid, network: a.network, encryption: a.encryption, hidden: hidden, disabled: disabled },
						verify: function(st) {
							return verify_interface(st, created, a.device, !disabled, a.ssid);
						}
					};
				});
			});
		}
	},

	/* 修改已有 AP Wi-Fi Interface；key 留空表示保留原密码 */
	update_interface: {
		args: { section: '', base_revision: '', device: '', ssid: '', network: '', encryption: '', key: '', hidden: true, disabled: true },
		call: function(req) {
			let a = req.args;
			let wl = read_wireless();
			let sec = wl[a.section] ?? null;

			if (type(a.section) != 'string' || !sec || !is_wifi_iface(sec)) {
				req.reply(fail('interface_not_found', 'Wi-Fi Interface 不存在'));
				return null;
			}

			if ((sec.mode ?? 'ap') != 'ap') {
				req.reply(fail('not_ap', '当前仅支持管理 AP 接口'));
				return null;
			}

			let device = a.device != null && a.device != '' ? a.device : (sec.device ?? '');

			if (!is_wifi_device(wl[device] ?? {})) {
				req.reply(fail('radio_not_found', '所属 Radio 不存在'));
				return null;
			}

			if (device != (sec.device ?? '') && ap_interface_count(wl, device) >= ap_interface_limit(device)) {
				req.reply(fail('interface_limit', `Radio ${device} 最多配置 ${ap_interface_limit(device)} 个 Wi-Fi Interface`));
				return null;
			}

			let ssid = a.ssid != null ? a.ssid : (sec.ssid ?? '');

			if (!is_ssid_valid(ssid)) {
				req.reply(fail('invalid_ssid', 'SSID 须为 1–32 字节，且不能包含控制字符'));
				return null;
			}

			let network = a.network != null && a.network != ''
				? a.network : (network_list(sec.network)[0] ?? '');

			let net = network_check(network, current_network_users(wl));

			if (!net.ok) {
				req.reply(net);
				return null;
			}

			let encryption = a.encryption != null && a.encryption != ''
				? a.encryption : (sec.encryption ?? 'psk2');

			if (!ENCRYPTIONS[encryption]) {
				req.reply(fail('invalid_encryption', '不支持的加密方式'));
				return null;
			}

			if (a.key != null && a.key != '' && !is_key_valid(a.key)) {
				req.reply(fail('invalid_key', '密码须为 8–63 位可打印 ASCII 字符'));
				return null;
			}

			if (encryption != 'none' && (a.key == null || a.key == '') &&
			    (sec.key == null || sec.key == '')) {
				req.reply(fail('key_required', '该加密方式需要设置密码'));
				return null;
			}

			let hidden = bool_value(a.hidden, sec.hidden == '1') === true;
			let disabled = bool_value(a.disabled, sec.disabled == '1') === true;

			if (!disabled && wl[device]?.disabled == '1') {
				req.reply(fail('radio_disabled', '所属 Radio 当前已禁用，请先启用 Radio'));
				return null;
			}

			return run_mutation(req, a.base_revision, function(current) {
				return mutate_wireless(function(cursor) {
					cursor.set('wireless', a.section, 'device', device);
					cursor.set('wireless', a.section, 'ssid', ssid);
					cursor.set('wireless', a.section, 'network', network);
					cursor.set('wireless', a.section, 'hidden', hidden ? '1' : '0');
					cursor.set('wireless', a.section, 'disabled', disabled ? '1' : '0');

					let er = set_encryption(cursor, a.section, encryption, a.key, sec);

					if (!er.ok)
						return er;

					return {
						ok: true,
						result: { section: a.section, device: device, ssid: ssid, network: network, encryption: encryption, hidden: hidden, disabled: disabled },
						verify: function(st) {
							return verify_interface(st, a.section, device, !disabled, ssid);
						}
					};
				});
			});
		}
	},

	/* 单独启停 AP Interface */
	set_interface_enabled: {
		args: { section: '', base_revision: '', enabled: true },
		call: function(req) {
			let a = req.args;
			let wl = read_wireless();
			let sec = wl[a.section] ?? null;

			if (type(a.section) != 'string' || !sec || !is_wifi_iface(sec)) {
				req.reply(fail('interface_not_found', 'Wi-Fi Interface 不存在'));
				return null;
			}

			if ((sec.mode ?? 'ap') != 'ap') {
				req.reply(fail('not_ap', '当前仅支持管理 AP 接口'));
				return null;
			}

			let enabled = bool_value(a.enabled, null);

			if (enabled == null) {
				req.reply(fail('invalid_enabled', 'enabled 必须为布尔值'));
				return null;
			}

			let device = sec.device ?? '';
			let ssid = sec.ssid ?? '';

			if (enabled && wl[device]?.disabled == '1') {
				req.reply(fail('radio_disabled', '所属 Radio 当前已禁用，请先启用 Radio'));
				return null;
			}

			return run_mutation(req, a.base_revision, function(current) {
				return mutate_wireless(function(cursor) {
					cursor.set('wireless', a.section, 'disabled', enabled ? '0' : '1');

					return {
						ok: true,
						result: { section: a.section, enabled: enabled },
						verify: function(st) {
							return verify_interface(st, a.section, device, enabled, ssid);
						}
					};
				});
			});
		}
	},

	/* 删除 AP Interface；不允许删除最后一个 wifi-iface */
	delete_interface: {
		args: { section: '', base_revision: '' },
		call: function(req) {
			let a = req.args;
			let wl = read_wireless();
			let sec = wl[a.section] ?? null;

			if (type(a.section) != 'string' || !sec || !is_wifi_iface(sec)) {
				req.reply(fail('interface_not_found', 'Wi-Fi Interface 不存在'));
				return null;
			}

			let total = 0;

			for (let k in wl)
				if (is_wifi_iface(wl[k]))
					total++;

			if (total <= 1) {
				req.reply(fail('last_interface', '不能删除最后一个 Wi-Fi Interface'));
				return null;
			}

			return run_mutation(req, a.base_revision, function(current) {
				return mutate_wireless(function(cursor) {
					cursor.delete('wireless', a.section);

					return {
						ok: true,
						result: { section: a.section, deleted: true },
						verify: function(st) {
							return interface_in_status(st, a.section) == null;
						}
					};
				});
			});
		}
	},

	/* 确认当前待确认任务，保留新配置 */
	confirm: {
		args: { task: '' },
		call: function(req) {
			let task = activeTask;

			if (!task || req.args.task != task.id || task.phase != 'pending_confirm') {
				req.reply(fail('task_not_found', '待确认任务不存在或已结束'));
				return;
			}

			if (task.deadline != null && time() > task.deadline) {
				req.reply(fail('task_expired', '确认时间已过，配置正在自动回滚'));
				return;
			}

			if (task.timer) {
				task.timer.cancel();
				task.timer = null;
			}

			let rev = task.written_revision;
			activeTask = null;
			req.reply({ ok: true, status: 'confirmed', revision: rev });
		}
	},

	/* 主动回滚，或报告冲突而不覆盖外部修改 */
	rollback: {
		args: { task: '' },
		call: function(req) {
			let task = activeTask;

			if (!task || req.args.task != task.id || task.phase != 'pending_confirm') {
				req.reply(fail('task_not_found', '待确认任务不存在或已结束'));
				return null;
			}

			if (task.timer) {
				task.timer.cancel();
				task.timer = null;
			}

			task.phase = 'rolling_back';
			let ticket = req.defer();

			restore_original(task, function(r) {
				if (r.ok) {
					activeTask = null;
					req.reply({ ok: true, status: 'rolled_back', revision: r.revision });
				}
				else {
					task.phase = r.code == 'conflict' ? 'conflict' : 'recovery_failed';
					task.error = r.error;
					let res = fail(r.code, r.error, { revision: config_revision(), task: task_summary() });
					res.rolled_back = false;
					req.reply(res);
				}
			});

			return ticket;
		}
	},

};

return { 'wifi.manager': methods };
