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
const ubus = require('ubus').connect();
const uloop = require('uloop');

const WIRELESS = 'wireless';
const WIRELESS_FILE = '/etc/config/wireless';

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
				req.reply({ ok: false, error: `network config unavailable: ${nets.error}`, networks: [] });
				return;
			}

			req.reply({ ok: true, networks: nets.networks });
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
					req.reply({ ok: false, error: `wireless status unavailable: ${st.error}`, revision: revision, radios: [] });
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

				req.reply({ ok: true, revision: revision, radios: radios });
			});

			return ticket;
		}
	}
};

return { 'wifi.manager': methods };
