// 测试用 fs 桩：只实现 wifi.manager 用到的 stat
return {
	stat: function(path) {
		return { size: 2048, mtime: 1765670400 };
	}
};
