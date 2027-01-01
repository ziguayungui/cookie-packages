// SPDX-License-Identifier: MIT
'use strict';
const access = loadfile('/usr/libexec/client-access.uc')();
return { 'client.access': {
	status: { call:function(req) { req.reply(access.status()); } },
	set_pause: { args:{ mac:'', seconds:0 }, call:function(req) { req.reply(access.set_pause(req.args)); } }
} };
