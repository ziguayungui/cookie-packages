// 测试用 fs 桩：stat/readfile/writefile 的内存文件
return {
	stat: function(path) {
		let s = global.mockWirelessRaw ?? '{}';
		return { size: length(s), mtime: 1765670400 };
	},
	readfile: function(path) {
		return global.mockWirelessRaw ?? '{}';
	},
	writefile: function(path, data) {
		global.mockWirelessRaw = data;
		return length(data);
	}
};
