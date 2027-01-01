// Run from the package root: ucode tests/run.uc < backend/rpcd/ucode/client.manager.uc
// No network or live configuration needed. Inject temporary fixture paths.
let fs = require('fs'), dir = fs.mkdtemp('/tmp/client-test.XXXXXX');
if (!dir) die('mkdtemp failed');
let source = fs.stdin.read('all');
source = replace(source, '/etc/client-manager.json', dir + '/profiles');
source = replace(source, '/usr/share/client-manager/oui.tsv', dir + '/oui');
source = replace(source, "return { 'client.manager':", "return { aggregate, save, profiles, candidate, 'client.manager':");
let api = loadstring(source)();
fs.writefile(dir + '/profiles', '{}');
fs.writefile(dir + '/oui', '001122\tFixture Vendor\n021122\tDo not use\n');
let s = {
	nets:[{name:'lan', dev:'br-lan', addresses:[{address:'192.168.1.1',mask:25}]}],
	hosts:[{mac:['00:11:22:33:44:55'], ip:'192.168.1.4'}],
	leases:['5000 00:11:22:33:44:55 192.168.1.4 Pixel-8 *', '5000 02:11:22:33:44:55 192.168.1.7 Alice *', '5000 00:11:22:33:44:88 192.168.1.129 upstream *'],
	neigh:['192.168.1.4 dev br-lan lladdr 00:11:22:33:44:55 REACHABLE', 'fe80::4 dev br-lan lladdr 00:11:22:33:44:55 STALE', '192.168.2.1 dev lan1 lladdr 00:11:22:33:44:88 REACHABLE'],
	fdb:['00:11:22:33:44:55 dev lan2 master br-lan', '00:11:22:33:44:88 dev lan1 master br-wan'],
	wifi:{ap0:{name:'lan', ssid:'test', band:'5 GHz', stations:['02:11:22:33:44:55  -49 dBm / -95 dBm']}}
};
function check(b, label) { if (!b) die(label); }
let out = api.aggregate(s, {}, 1000, []).clients;
check(length(out) == 2, 'WAN excluded');
let a = out[0], b = out[1];
check(a.port == 'lan2' && a.reserved_ip == '192.168.1.4' && length(a.ipv4) == 1 && length(a.ipv6) == 1, 'wired');
check(a.model_source == 'hostname' && a.vendor == 'Fixture Vendor', 'OUI and model');
check(b.signal == -49 && b.status == 'online' && !b.vendor && !b.model, 'private WiFi');
for (let h in ['Galaxy-S23','iPhone-15-Pro','Pixel-8','Redmi-Note-12']) check(api.candidate(h), h);
let p = {mac:a.mac,alias:'主机',manufacturer:'user vendor',model:'custom'};
check(api.save(p).ok, 'save');
a = api.aggregate(s, api.profiles(), 1001, []).clients[0];
check(a.alias == '主机' && a.vendor_source == 'user' && a.model == 'custom', 'override');
p.alias = 'bad\nname'; check(!api.save(p).ok, 'control character');
p.alias = p.model = p.manufacturer = ''; check(api.save(p).ok && !length(api.profiles()), 'clear');
s.neigh = []; s.fdb = []; s.wifi = {};
check(api.aggregate(s, {}, 1050, []).clients[0].status == 'recent', 'recent');
check(api.aggregate(s, {}, 1500, []).clients[0].status == 'offline', 'offline');
fs.unlink(dir + '/profiles'); fs.unlink(dir + '/oui'); fs.rmdir(dir);
print('client-manager fixtures passed\n');
