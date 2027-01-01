// SPDX-License-Identifier: MIT
// Run from package directory. No real subprocess, nft or ubus calls.
'use strict';
const fs = require('fs');
const src = fs.readfile('client-access.uc');
let mac = '02:AA:00:00:00:01', neigh = '192.168.1.8 dev br-lan lladdr 02:aa:00:00:00:01 STALE \n';
let lease = '', own = '', active = false, writes = [], fail = false;
function cmp(key, right) { return { match:{ op:'==', left:{ meta:{ key } }, right } }; }
function zone(name, devices) {
	return { rule:{ expr:[cmp('iifname', devices), { jump:{ target:'forward_' + name } }] } };
}
let zones = [ { chain:{ name:'forward', hook:'forward', prio:0 } }, zone('lan','br-lan'), zone('wan',{ set:['pon0','lan1'] }) ];
function rule(dst) {
	return { rule:{ chain:'restrict', expr:[cmp('iifname','br-lan'), cmp('oifname',dst),
		{ match:{ op:'==', left:{payload:{protocol:'ether',field:'saddr'}}, right:'@paused' } }, { drop:null }] } };
}
let elem = { val:lc(mac), expires:899, timeout:900 };
let table = [ { table:{ name:'client_access', family:'inet', comment:'client-access:v1', handle:45 } },
	{ set:{ name:'paused', flags:['timeout'], type:'ether_addr', elem:[{elem}] } },
	{ chain:{ name:'restrict', type:'filter', hook:'forward', prio:-5, policy:'accept' } }, rule('pon0'), rule('lan1') ];
function output(rows) { return sprintf('%J', { nftables:[{metainfo:{json_schema_version:1}}, ...rows] }); }
global.mock = {
	readfile: path => path == '/tmp/dhcp.leases' ? lease : own,
	glob: () => ['router'],
	popen: function(cmd, mode) {
		if (mode == 'w' && cmd == '/usr/sbin/nft -f -') return {
			write: function(batch) {
				push(writes,batch);
				if (!fail) active = index(batch,'add element') >= 0;
				return length(batch);
			}, close: () => fail ? 1 : 0
		};
		let responses = {
			'/usr/sbin/nft -j list chain inet fw4 forward':output(zones),
			'/usr/sbin/nft -j list tables':output(active ? [table[0]] : []),
			'/usr/sbin/nft -j list table inet client_access':output(table),
			'ip neigh show':neigh,
			'ip -4 route show':'192.168.1.0/24 dev br-lan proto kernel scope link src 192.168.1.1\n'
		};
		assert(exists(responses,cmd),cmd);
		return { read: () => responses[cmd], close: () => 0 };
	}
};
delete global.ARGV;
let code = replace(src, "require('fs')", 'global.mock');
assert(index(code,'global.mock') >= 0 && index(code,"require('fs')") < 0);
let access = loadstring(code)();
function set(seconds) { return access.set_pause({mac,seconds}); }
assert(access.status().ok && !length(access.status().paused));
for (let bad in ['900', null, 900.0, false, 1, -1, 3601]) assert(!set(bad).ok);
for (let bad in [null, '00:00:00:00:00:00','01:02:03:04:05:06',mac+'\n',mac+';id', '02:00:00:00:00:00'])
	assert(!access.set_pause({mac:bad,seconds:900}).ok);
own = mac; assert(!set(900).ok); own = '';
neigh = replace(neigh, 'br-lan', 'pon0'); assert(!set(900).ok);
lease = '0 '+mac+' 192.168.2.4 name *'; assert(!set(900).ok);
lease = '1 '+mac+' 192.168.1.4 name *'; assert(!set(900).ok);
assert(!length(writes));
lease = '0 '+mac+' 192.168.1.4 name *';
let result = set(900); assert(result.ok, result.error);
assert(index(writes[0], 'create table inet client_access') == 0);
assert(index(writes[0], 'hook forward priority -5') >= 0);
for (let d in ['pon0','lan1']) assert(index(writes[0],`iifname "br-lan" oifname "${d}" ether saddr @paused drop`) > 0);
assert(access.status().paused[0].mac === mac && access.status().paused[0].remaining === 899);
elem.expires = 40; assert(access.status().paused[0].remaining === 40);
lease = ''; neigh = replace(neigh,'pon0','br-lan');
assert(set(1800).ok && index(writes[1],'delete element') == 0 && index(writes[1],'timeout 1800s') > 0);
fail = true; assert(!set(3600).ok); fail = false;
neigh = ''; assert(set(0).ok && set(0).ok && length(writes) == 4);
active = true; table[0].table.comment = 'foreign';
assert(!access.status().ok && !set(0).ok && length(writes) == 4);
table[0].table.comment = 'client-access:v1';
zones[2] = zone('wan','br-lan'); assert(!access.status().ok);
zones[2] = zone('wan','wan*'); assert(!access.status().ok);
zones[2] = zone('wan','wan2'); assert(!access.status().ok && length(writes) == 4);
global.ARGV = ['reconcile']; loadstring(code)();
assert(writes[4] == 'delete table inet handle 45\n');
print('client-access: OK\n');
