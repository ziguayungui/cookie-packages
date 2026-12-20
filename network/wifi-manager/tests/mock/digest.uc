// 测试用 digest 桩：对内存文件内容做稳定哈希（仅用于离线测试）
const fs = require('fs');

function hash(data) {
	let h = 0;
	let n = length(data);

	for (let i = 0; i < n; i++)
		h = (h * 31 + ord(data, i)) % 2147483647;

	return sprintf('%08x', h);
}

return {
	sha256: function(data) { return hash(data ?? ''); },
	sha256_file: function(path) { return hash(fs.readfile(path) ?? ''); }
};
