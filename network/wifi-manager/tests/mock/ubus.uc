// 测试用 ubus 桩：按 fixture 模拟 ubus.defer 的异步回调约定
return {
	connect: function() {
		return {
			defer: function(opts) {
				let f = global.fixtures ?? {};
				let code = 0;
				let data = null;

				if (opts.object == 'network.wireless' && opts.method == 'status') {
					/* 与真实 ucode-mod-ubus 一致：对象不存在时返回 null 且不调用 cb */
					if (f.status == null)
						return null;

					data = f.status;
				}
				else if (opts.object == 'iwinfo' && opts.method == 'devices') {
					data = f.iwinfo_devices ?? { devices: [] };
				}
				else if (opts.object == 'iwinfo' && opts.method == 'info') {
					data = (f.iwinfo_info ?? {})[opts.data?.device] ?? null;
					if (data == null) code = 5;
				}
				else if (opts.object == 'iwinfo' && opts.method == 'freqlist') {
					data = (f.iwinfo_freqlist ?? {})[opts.data?.device] ?? { results: [] };
				}
				else if (opts.object == 'iwinfo' && opts.method == 'txpowerlist') {
					data = (f.iwinfo_txpowerlist ?? {})[opts.data?.device] ?? { results: [] };
				}
				else if (opts.object == 'iwinfo' && opts.method == 'countrylist') {
					data = (f.iwinfo_countrylist ?? {})[opts.data?.device] ?? { results: [] };
				}
				else if (opts.object == 'iwinfo' && opts.method == 'scan') {
					data = (f.iwinfo_scan ?? {})[opts.data?.device] ?? { results: [] };
				}
				else if (opts.object == 'hostapd.' + (opts.data?.ifname ?? '') && opts.method == 'get_status') {
					data = null;
				}
				else if (substr(opts.object, 0, 8) == 'hostapd.' && opts.method == 'get_status') {
					data = (f.hostapd_status ?? {})[opts.object] ?? null;
					if (data == null) code = 5;
				}
				else if (opts.object == 'network' && opts.method == 'reload') {
					data = {};
				}
				else {
					code = 5;
				}

				if (opts.cb)
					opts.cb(code, data);

				return { 'mock.deferred': true };
			}
		};
	}
};
