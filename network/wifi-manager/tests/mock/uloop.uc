// 测试用 uloop 桩：定时器同步执行，便于离线断言
return {
	timer: function(ms, cb) {
		cb();
		return {
			set: function() { return true; },
			cancel: function() { return true; }
		};
	}
};
