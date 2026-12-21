// Offline fs stub for network-manager tests.
return {
	readfile: function(path) {
		let f = global.fixtures ?? {};
		if (path == '/etc/config/network') return sprintf('%J', f.network ?? {});
		if (path == '/etc/config/dhcp') return sprintf('%J', f.dhcp ?? {});
		if (path == '/etc/config/firewall') return sprintf('%J', f.firewall ?? {});
		if (path == '/etc/config/wireless') return sprintf('%J', f.wireless ?? {});
		return null;
	},
	stat: function(path) {
		return null;
	},
	writefile: function(path, data) { return length(data); },
	rename: function(a, b) { return true; },
	popen: function(cmd, mode) {
		let out = '';
		let f = global.fixtures ?? {};
		if (index(cmd, 'network.interface dump') >= 0)
			out = global.nmDumpOverride != null ? global.nmDumpOverride : sprintf('%J', f.dump ?? {});
		else if (index(cmd, 'network.device status') >= 0)
			out = sprintf('%J', f.devices ?? {});
		else if (index(cmd, 'network.interface.lan status') >= 0)
			out = sprintf('%J', { up: true, 'ipv4-address': f.dump?.interface?.[0]?.['ipv4-address'] ?? [] });
		else if (index(cmd, 'sleep') >= 0 || index(cmd, 'reload') >= 0 || index(cmd, 'drain') >= 0 || index(cmd, 'restart') >= 0)
			out = '';
		return { read: function(how) { return out; }, close: function() {} };
	}
};
