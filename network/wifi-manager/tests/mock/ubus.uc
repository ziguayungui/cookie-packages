// 测试用 ubus 桩：按 fixture 返回 network.wireless status / iwinfo devices
return {
	connect: function() {
		return {
			call: function(opts) {
				let f = global.fixtures ?? {};

				if (opts.object == 'network.wireless' && opts.method == 'status') {
					if (f.status == null)
						die('mock: ubus unavailable');
					return f.status;
				}

				if (opts.object == 'iwinfo' && opts.method == 'devices')
					return f.iwinfo_devices ?? [];

				if (opts.object == 'ubus' && opts.method == 'list')
					return { 'iwinfo': {} };

				die(sprintf('mock: unsupported call %s.%s', opts.object, opts.method));
			}
		};
	}
};
