// Offline UCI stub: returns fixture config for read-only tests.
return {
	cursor: function() {
		return {
			load: function(name) { return true; },
			get_all: function(name, section) { let c=(global.fixtures ?? {})[name] ?? {}; return section != null ? (c[section] ?? null) : c; }
			,get: function(name, section) { return null; }
		};
	}
};
