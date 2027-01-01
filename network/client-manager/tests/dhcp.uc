// ucode tests/dhcp.uc < files/client-manager-dhcp.uc
const fs = require('fs');
let dir = fs.mkdtemp('/tmp/client-dhcp-test.XXXXXX');
if (!dir) die('mkdtemp failed');
let path = dir+'/data';
let source = replace(fs.stdin.read('all'), '/tmp/run/client-manager-dhcp.json', path);
let api = loadstring(replace(source, "event(getenv('ACTION')", "return { hint,event }; event(getenv('ACTION')"))();
function check(ok, message) { if (!ok) die(message); }
let mac = '02:11:22:33:44:55', ip = '192.168.1.10';
for (let bad in ['MSFT 5.0', 'android-dhcp-13', 'HP JetDirect;id', 'SmartPlug\nfoo', 'Apple']) check(!api.hint(bad), 'ambiguous or unsafe: '+bad);
api.event('add', mac, ip, 'HP JetDirect', 100);
let text = fs.readfile(path), data = json(text);
check(data[mac].kind == '打印机' && data[mac].until == 86500 && index(text, 'JetDirect') < 0, 'minimal cache');
api.event('update', mac, ip, '', 200);
check(json(fs.readfile(path))[mac].until == 86500, 'empty update cannot extend');
api.event('remove', mac, ip, '', 300);
check(!length(json(fs.readfile(path))), 'remove');
api.event('add', mac, ip, 'Network Camera', 400);
api.event('update', mac, ip, '', 87000);
check(!length(json(fs.readfile(path))), 'prune');
fs.unlink(path); fs.unlink(path+'.lock'); fs.rmdir(dir);
print('client-manager DHCP fixture passed\n');
