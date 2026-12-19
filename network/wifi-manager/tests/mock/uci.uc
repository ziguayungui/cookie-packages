// 测试用 uci 桩：从 fixture 直接返回配置表
return {
	cursor: function() {
		return {
			load: function(name) {
				return true;
			},
			get_all: function(name) {
				let f = global.fixtures ?? {};
				return f[name] ?? {};
			}
		};
	}
};
