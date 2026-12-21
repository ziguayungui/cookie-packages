// Offline UCI stub: returns fixture config for read-only tests.
return {
	cursor: function() {
		return {
			load: function(name) { return true; },
			get_all: function(name) { return (global.fixtures ?? {})[name] ?? {}; }
			,get: function(name, section) { return null; }
		};
	}
};
