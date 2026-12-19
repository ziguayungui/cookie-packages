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
//   - call(req) 中可用 req.args / req.info / req.reply(obj) / req.error(code, msg)
//   - 依赖 ucode-mod-ubus、ucode-mod-uci、ucode-mod-fs（目标镜像已内置）

'use strict';

const fs = require('fs');
const uci = require('uci');
const ubus = require('ubus').connect();

const WIRELESS = 'wireless';
const WIRELESS_FILE = '/etc/config/wireless';

// 明确允许挂接无线 AP 的 Network 白名单。首轮留空：仅依赖固定规则判定。
const NETWORK_ALLOWLIST = {};

/**
 * 调用 ubus 并把异常转成结果对象，避免单个子系统故障导致整个方法失败。
 */
function ubus_call(object, method, data) {
	let res = null;

	try {
		res = ubus.call({ object: object, method: method, data: data ?? {} });
	}
	catch (e) {
		return { ok: false, error: `${e}` };
	}

	return { ok: true, data: res };
}

/**
 * 配置修订标识：size+mtime。
 * 局限：同一秒内等长改写无法区分。首轮可接受，写入闭环上线前需换内容摘要。
 */
function config_revision() {
	try {
		let st = fs.stat(WIRELESS_FILE);
		return `size=${st.size};mtime=${st.mtime}`;
	}
	catch (e) {
		return null;
	}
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
 * 网络运行时状态（netifd/wireless.c 核对）：
 *   { '<radio>': { up, pending, autostart, disabled, retry_setup_failed, config, interfaces: [
 *        { section, ifname, config, vlans: [], stations: [] } ] } }
 */
function wireless_status() {
	let r = ubus_call('network.wireless', 'status');

	if (!r.ok || type(r.data) !== 'object')
		return { ok: false, error: r.ok ? 'unexpected status payload' : r.error, radios: {} };

	return { ok: true, radios: r.data };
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
 * iwinfo 能力查询。只用已核对存在的方法；驱动不支持时返回空/错误，不伪造数据。
 */
function iwinfo_devices() {
	let r = ubus_call('iwinfo', 'devices');
	return r.ok ? (r.data ?? []) : [];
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

			req.reply({
				revision: config_revision(),
				iwinfo_devices: iwinfo_devices(),
				wireless_status: ubus_call('network.wireless', 'status'),
				uci_wireless_sections: map(keys(wl), k => `${k}:${wl[k]['.type']}`),
				wifi_iface_sections: ifaces,
				iwinfo_object: ubus_call('ubus', 'list', { name: 'iwinfo' })
			});
		}
	},

	/* Radio 列表 */
	radios: {
		args: {},
		call: function(req) {
			let wl = read_wireless();
			let st = wireless_status();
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
					country: sec.country ?? null,
					txpower: sec.txpower ?? null,
					disabled: sec.disabled === '1',
					interfaces: ifaces,
					runtime: st.ok ? radio_runtime(st.radios, name) : null
				});
			}

			req.reply({
				revision: config_revision(),
				status_ok: st.ok,
				status_error: st.ok ? null : st.error,
				iwinfo_devices: iwinfo_devices(),
				radios: list
			});
		}
	},

	/* Wi-Fi Interface 列表：配置 + 运行时 + Network 可判定性 */
	interfaces: {
		args: {},
		call: function(req) {
			let wl = read_wireless();
			let st = wireless_status();
			let rt = st.ok ? runtime_by_section(st.radios) : {};
			let list = [];
			let users = {};

			for (let k in wl) {
				let sec = wl[k];

				if (!is_wifi_iface(sec))
					continue;

				for (let n in (sec.network ?? []))
					users[n] = true;

				push(list, {
					section: k,
					ssid: sec.ssid ?? null,
					device: sec.device ?? null,
					mode: sec.mode ?? null,
					network: sec.network ?? [],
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
				status_ok: st.ok,
				status_error: st.ok ? null : st.error,
				interfaces: list,
				networks: nets.networks,
				networks_ok: nets.ok,
				networks_error: nets.ok ? null : nets.error
			});
		}
	},

	/* Network 列表与可关联性 */
	networks: {
		args: {},
		call: function(req) {
			let wl = read_wireless();
			let users = {};

			for (let k in wl) {
				if (!is_wifi_iface(wl[k]))
					continue;

				for (let n in (wl[k].network ?? []))
					users[n] = true;
			}

			let nets = read_networks(users);

			if (!nets.ok) {
				req.error(5, `network config unavailable: ${nets.error}`);
				return;
			}

			req.reply({ networks: nets.networks });
		}
	},

	/* 运行状态汇总 */
	status: {
		args: {},
		call: function(req) {
			let st = wireless_status();

			if (!st.ok) {
				req.error(5, `wireless status unavailable: ${st.error}`);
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

			req.reply({ revision: config_revision(), radios: radios });
		}
	}
};

return { 'wifi.manager': methods };
