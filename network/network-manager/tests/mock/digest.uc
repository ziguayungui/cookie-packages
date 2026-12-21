// Offline digest stub: deterministic hash for test fixtures.
function hash(data) {
	let h = 0;
	let s = data ?? '';
	for (let i = 0; i < length(s); i++)
		h = (h * 31 + ord(s, i)) % 2147483647;
	return sprintf('%08x', h);
}

return {
	sha256: function(data) { return hash(data); },
	sha256_file: function(path) { return hash(require('fs').readfile(path) ?? ''); }
};
