// Run from the package root: ucode tests/run.uc < backend/rpcd/ucode/client.manager.uc
// No network or live configuration needed. Inject temporary fixture paths.
let fs = require('fs'), dir = fs.mkdtemp('/tmp/client-test.XXXXXX');
if (!dir) die('mkdtemp failed');
let source = fs.stdin.read('all');
source = replace(source, '/etc/client-manager.json', dir + '/profiles');
source = replace(source, '/etc/client-manager-history.json', dir + '/history');
source = replace(source, '/usr/share/client-manager/oui.tsv', dir + '/oui');
source = replace(source, '/usr/share/client-manager/oui-extra.tsv', dir + '/extra');
source = replace(source, "return { 'client.manager':", "return { aggregate, save, profiles, candidate, stationStats, deviceType, validPort, updateHistory, loadHistory, markKnown, archivedRow, 'client.manager':");
let api = loadstring(source)();
fs.writefile(dir + '/profiles', '{}');
fs.writefile(dir + '/oui', '001122\tFixture Vendor\n021122\tDo not use\n');
fs.writefile(dir + '/extra', '0011223\tMedium\n001122334\tSpecific\n021122334\tIgnore\n');
function check(b, label) { if (!b) die(label); }
let stats = api.stationStats('ap0', ['Station 02:11:22:33:44:55 (on ap0)', '\trx bytes:\t9007199254740993', '\ttx bytes:\t0',
	'Station 02:11:22:33:44:56 (on ap0)', '\trx bytes:\t5']);
check(!stats['02:11:22:33:44:56'], 'incomplete sample');
check(!api.validPort('eth0\nid') && !api.validPort('a;id') && !api.validPort('../lan2') && api.validPort('phy0-ap0'), 'shell-safe ports');
let s = {
	portStats:(p, br) => ({source:'port', id:'port:'+p, sampled_ms:1234, rx_bytes:'10', tx_bytes:'12'}),
	nets:[{name:'lan', dev:'br-lan', members:['lan2','ap0'], addresses:[{address:'192.168.1.1',mask:25}]}],
	hosts:[{mac:['00:11:22:33:44:55'], ip:'192.168.1.4'}],
	leases:['5000 00:11:22:33:44:55 192.168.1.4 Pixel-8 *', '5000 02:11:22:33:44:55 192.168.1.7 Alice *', '5000 00:11:22:33:44:88 192.168.1.129 upstream *'],
	neigh:['192.168.1.4 dev br-lan lladdr 00:11:22:33:44:55 REACHABLE', 'fe80::4 dev br-lan lladdr 00:11:22:33:44:55 STALE', '192.168.2.1 dev lan1 lladdr 00:11:22:33:44:88 REACHABLE'],
	fdb:['00:11:22:33:44:55 dev lan2 master br-lan', '00:11:22:33:44:88 dev lan1 master br-wan'],
	wifi:{ap0:{stats, name:'lan', ssid:'test', band:'5 GHz', stations:['02:11:22:33:44:55  -49 dBm / -95 dBm']}}
};
let out = api.aggregate(s, {}, 1000, []).clients;
check(length(out) == 2, 'WAN excluded');
let a = out[0], b = out[1];
check(a.observed && b.observed, 'presence from live sources');
check(a.port == 'lan2' && a.reserved_ip == '192.168.1.4' && length(a.ipv4) == 1 && length(a.ipv6) == 1, 'wired');
check(a.model_source == 'hostname' && a.vendor == 'Specific', 'OUI and model');
check(b.signal == -49 && b.status == 'online' && !b.vendor && !b.model, 'private WiFi');
for (let h in ['Galaxy-S23','iPhone-15-Pro','Pixel-8','Redmi-Note-12','Redmi-Note-12-Turbo']) check(api.candidate(h), h);
check(a.device_type == '手机' && a.type_source == 'hostname' && !a.local_mac && b.local_mac && !b.device_type, 'type and MAC');
check(a.traffic.source == 'port' && a.traffic.id == 'port:lan2', 'single port');
check(b.traffic.source == 'station' && b.traffic.rx_bytes === '9007199254740993' && b.traffic.tx_bytes === '0' && b.traffic.sampled_ms > 0, 'station precision');
for (let name, kind in {iPad:'平板', 'smart-TV':'电视', 'desktop-A':'电脑', DiskStation:'存储', LaserJet:'打印机', PS5:'游戏机', 'IP-Camera':'摄像头', 'SmartPlug':'智能家居', 'Wifi-Router':'网络设备', Alice:''})
	check(api.deviceType(name) == kind, name);
let types = api.aggregate(s, {'00:11:22:33:44:55':{model:'iPad Pro'}}, 1000, []).clients[0];
check(types.device_type == '平板' && types.type_source == 'user', 'user overrides hostname');
push(s.fdb, '00:11:22:39:44:56 dev lan2 master br-lan', '00:11:22:49:44:57 dev lan2 master br-lan');
let shared = api.aggregate(s, {}, 1000, []).clients;
check(!shared[0].traffic && !shared[2].traffic && !shared[3].traffic, 'shared port');
check(shared[2].vendor == 'Medium' && shared[3].vendor == 'Fixture Vendor', '7 and 6 fallback');
pop(s.fdb); pop(s.fdb);
s.nets[0].members = [];
check(!api.aggregate(s, {}, 1000, []).clients[0].traffic, 'unverified bridge member');
let p = {mac:a.mac,alias:'主机',manufacturer:'user vendor',model:'custom'};
check(api.save(p).ok, 'save');
a = api.aggregate(s, api.profiles(), 1001, []).clients[0];
check(a.alias == '主机' && a.vendor_source == 'user' && a.model == 'custom', 'override');
p.alias = 'bad\nname'; check(!api.save(p).ok, 'control character');
p.alias = p.model = p.manufacturer = ''; check(api.save(p).ok && !length(api.profiles()), 'clear');
p.category = '摄像头';
check(api.save(p).ok, 'category only');
delete p.category;
check(api.save(p).ok && api.profiles()[a.mac].category == '摄像头', 'old RPC preserves category');
p.category = ''; p.model = 'iPad';
check(api.save(p).ok, 'default category');
let manual = api.aggregate(s, api.profiles(), 1001, []).clients[0];
check(manual.category == '摄像头' && manual.device_type == '摄像头' && manual.type_source == 'manual', 'manual override');
p.category = 'invalid'; check(!api.save(p).ok && api.profiles()[a.mac].category == '摄像头', 'invalid category');
p.category = 'auto'; p.model = '';
check(api.save(p).ok && !length(api.profiles()), 'auto clears category');
s.hints = {}; s.uptime = 100;
s.hints[b.mac] = {kind:'智能家居', ip:'192.168.1.7', until:200};
let inferred = api.aggregate(s, {}, 1001, []).clients[1];
check(inferred.type_source == 'dhcp' && inferred.device_type == '智能家居' && !inferred.vendor && !inferred.category, 'passive only');
s.uptime = 201; check(!api.aggregate(s, {}, 1001, []).clients[1].device_type, 'expired hint');
s.uptime = 100; s.hints[b.mac].ip = '192.168.1.20';
check(!api.aggregate(s, {}, 1001, []).clients[1].device_type, 'wrong lease');
s.neigh = []; s.fdb = []; s.wifi = {};
let idle = api.aggregate(s, {}, 1050, []).clients;
check(idle[0].status == 'unknown' && idle[0].observed === false && length(idle[0].ipv4) == 1, 'lease is not presence');
check(idle[1].status == 'unknown' && idle[1].observed === false, 'WiFi lease is not presence');
s.neigh = ['fe80::108 dev br-lan lladdr 02:11:22:33:44:55 STALE'];
let stale = api.aggregate(s, {}, 1050, []).clients[1];
check(stale.status == 'unknown' && stale.observed === false && index(stale.ipv6, 'fe80::108') >= 0, 'stale is address only');
s.neigh = ['fe80::beef dev br-lan lladdr 02:11:22:33:44:99 STALE'];
let phantom = false;
for (let c in api.aggregate(s, {}, 1050, []).clients) if (c.mac == '02:11:22:33:44:99') phantom = true;
check(!phantom, 'stale cannot create a row');
s.neigh = ['192.168.1.4 dev br-lan lladdr 00:11:22:33:44:55 DELAY'];
let probing = api.aggregate(s, {}, 1050, []).clients[0];
check(probing.observed === true && probing.status == 'recent', 'active neighbor probe');
s.neigh = [];
s.fdb = ['00:11:22:33:44:55 dev ap0 master br-lan'];
s.wifi = {ap0:{stats, name:'lan', ssid:'test', band:'5 GHz', stations:[], assocKnown:true}};
let wifiIdle = api.aggregate(s, {}, 1050, []).clients[0];
check(wifiIdle.observed === false && wifiIdle.connection == 'unknown', 'unassociated WiFi FDB is not presence');
s.wifi.ap0.stations = ['00:11:22:33:44:55  -50 dBm'];
let wifiLive = api.aggregate(s, {}, 1050, []).clients[0];
check(wifiLive.observed === true && wifiLive.status == 'online', 'association is presence');
s.wifi.ap0.assocKnown = false; s.wifi.ap0.stations = [];
let wifiFallback = api.aggregate(s, {}, 1050, []).clients[0];
check(wifiFallback.observed === true && wifiFallback.status == 'recent', 'WiFi FDB fallback when assoclist unavailable');
s.fdb = []; s.wifi = {};

// Historical sightings: first overview is a quiet baseline, then new MACs
// remain flagged until explicitly acknowledged and survive a module reload.
let now = 2000000000;
let hist = api.updateHistory(out, now, []);
check(hist && length(keys(hist.devices)) == 2, 'initial baseline');
check(hist.devices[out[0].mac].acknowledged === true && hist.devices[out[0].mac].last_seen == now, 'baseline quiet');
check(fs.readfile(dir + '/history') != null, 'baseline saved');
api.updateHistory(out, now + 10, []);
let fresh = { mac:'00:11:22:33:44:66', hostname:'Fresh-Phone', observed:true, status:'online',
	ipv4:['192.168.1.9'], ipv6:[], connection:'wifi', port:'ap0', ssid:'test', band:'5 GHz' };
hist = api.updateHistory([...out, fresh], now + 20, []);
check(hist.devices[fresh.mac].acknowledged === false && hist.devices[fresh.mac].first_seen == now + 20, 'new sighting');
let reloaded = loadstring(source)();
check(length(keys(reloaded.loadHistory([]).devices)) == 3, 'persisted reload');
check(reloaded.markKnown(fresh.mac, now + 30, []).ok, 'acknowledge');
check(reloaded.loadHistory([]).devices[fresh.mac].acknowledged === true, 'ack survives reload');
check(!reloaded.markKnown('00:11:22:33:44:99', now + 30, []).ok, 'unknown ack rejected');
let old = reloaded.archivedRow(fresh.mac, reloaded.loadHistory([]).devices[fresh.mac], {}, now + 40);
check(old.archived && old.is_new === false && old.first_seen == now + 20 && old.last_seen == now + 20, 'archive projection');
check(reloaded.archivedRow(fresh.mac, reloaded.loadHistory([]).devices[fresh.mac], {}, now + 500).status == 'offline', 'archive offline');
let ignored = { ...fresh, mac:'00:11:22:33:44:77', observed:false };
reloaded.updateHistory([...out, ignored], now + 50, []);
check(!reloaded.loadHistory([]).devices[ignored.mac], 'config only not sighting');
let many = [];
for (let i = 0; i < 520; i++) push(many, {...fresh, mac:sprintf('02:11:22:33:%02x:%02x', int(i / 256), i % 256), observed:true, status:'online'});
api.updateHistory(many, now + 70, []);
check(length(keys(api.loadHistory([]).devices)) == 512, 'capacity bound');
let corruptPath = dir + '/corrupt';
fs.writefile(corruptPath, 'not history');
let broken = loadstring(replace(source, dir + '/history', corruptPath))();
let warn = [];
check(broken.updateHistory(out, now, warn) === null && length(warn) > 0, 'corrupt refused');
check(fs.readfile(corruptPath) == 'not history', 'corrupt untouched');
check(!broken.markKnown(fresh.mac, now, []).ok, 'broken ack rejected');
fs.unlink(dir + '/history'); fs.unlink(dir + '/history.lock');
fs.unlink(corruptPath);
fs.unlink(dir + '/extra'); fs.unlink(dir + '/profiles'); fs.unlink(dir + '/oui'); fs.rmdir(dir);
print('client-manager fixtures passed\n');
