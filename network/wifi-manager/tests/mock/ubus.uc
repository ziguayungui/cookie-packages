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
