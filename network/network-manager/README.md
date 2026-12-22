# Network Manager (backend)

Standalone OpenWrt network management backend, independent from `wifi-manager`. It exposes the rpcd/ubus object `network.manager`; the UI is the separate `luci-app-network-manager` package.

## Package

- `network-manager` 0.1.0-r29 (`noarch`)
- Depends: `rpcd`, `rpcd-mod-ucode`, `ucode-mod-uci`, `ucode-mod-fs`, `ucode-mod-digest`
- Install path: `network/network-manager` in `cookie-packages`

## Implemented slices (0.1.0-r29)

Read-only:

- `status` → `{ ok, revision, task }` where `revision` hashes `/etc/config/network` + `/etc/config/dhcp`.
- `overview` → real UCI + netifd facts:
  - `lan`: editable main network card — IPv4 CIDR, interface/device, DHCP pool + lease, runtime IPv4 addresses, bound Wi-Fi SSIDs, bridge members;
  - `wan`: all interfaces in firewall zone `wan` with proto/device/up/IPv4/gateway/DNS;
  - `ports`: non-Wi-Fi/non-bridge/non-loopback netifd devices with link, speed, owner network and bridge;
  - `task`: persisted pending transaction summary, including old/new host and CIDR.

Writable in this slice (only main LAN `lan`, protocol `static`):

- `update_wan {name, base_revision, proto, ipaddr?, gateway?, dns?, username?, password?, timeout?}`: edit an existing IPv4 WAN (`dhcp`, `static`, `pppoe`) with the same durable pending transaction. Static validates CIDR, gateway, DNS list and subnet conflict; PPPoE password is write-only and blank keeps the existing password. `overview` only exposes `has_password`, never `password`; `wan6` stays read-only.
- `save_reservation {section?, base_revision, name?, mac, ip, timeout?}` / `delete_reservation {section, base_revision, timeout?}`: DHCP host reservations (MAC list, IPv4 in LAN subnet, optional hostname; duplicates rejected; same durable transaction kind `reservation`).
- `update_lan {base_revision, ipaddr, dhcp_start, dhcp_end, leasetime, timeout?}`:
  - validates IPv4 CIDR, RFC1918-only subnet, prefix 8–29;
  - validates DHCP range inside subnet, excludes router/network/broadcast, max 4096;
  - rejects overlap with other static interface subnets and runtime WAN/local addresses (e.g. `wan2` upstream subnet);
  - validates lease time and detects no-change;
  - updates UCI `network.lan.ipaddr` and `dhcp.lan.start/limit/leasetime`;
  - `update_lan` 还支持 DHCPv4 开关（`dhcp_enabled=1/0`，省略保持原状）和 DHCP 下发的自定义 IPv4 DNS（`dns_changed=true` + `dns`，留空清除；保留其他 `dhcp_option`，设置 `6,...` 项），写入 `dhcp.lan.ignore` / `dhcp_option`;
  - returns `pending_confirm` with a durable task id.
- `confirm {task}` / `rollback {task}`.

Not in this slice: guest/IoT network profiles, VLANs, firewall/port forwarding, IPv6 editing, port role edits, external-change conflict detection during the pending window. WAN editing now covers DHCP/static IPv4/PPPoE on existing `wan`/`wan2`; `wan6` stays read-only. LAN/Wi-Fi management remain independent.

## Durable commit-confirm (the part Wi-Fi transactions do not yet have)

Unlike the Wi-Fi manager's in-memory rpcd task, this package persists a transaction in `/etc/network-manager/pending` and uses an independent watchdog:

- `files/network-manager-pending`: flock-serialized snapshot/finalize/confirm/rollback helper.
- `files/network-manager-wait`: detached per-transaction watchdog started with `setsid`; survives rpcd restart and network reload. On timeout it restores `before.network`/`before.dhcp`, reloads, and removes pending state.
- `files/network-manager.init` (`START=18`, before network's START=20): at boot, before network starts, a leftover `pending` transaction is rolled back; a `confirmed` transaction is finalized to its final snapshot. The separate `pending` directory makes partial writes impossible (backed by a temporary directory rename).
- Default timeout 120 s (API-only `timeout` accepts 15–300 s for testing). The old LAN IP is appended as a temporary secondary address while an IP change is pending, so the current browser origin/session remains usable for confirmation. On confirm, the final snapshot removes the alias; `needs_final` tells the UI to redirect to the new LAN host (session cookie changes require re-login).
- After each reload, the helper restarts `dnsmasq`, `odhcpd` and `dropbear` so SSH follows the primary address rather than staying bound to a removed alias.
- Runtime verification: before returning `pending_confirm`, netifd `network.interface.lan` must be `up` and report the requested IPv4 address/prefix. A failed check triggers rollback and returns `apply_failed`.
- rpcd restart/reboot tests are performed: pending state is in files, the wait process is separate, and boot reverts an unconfirmed transaction before netd starts. A transaction visible after rpcd restart can still be rolled back/confirmed.

Known limits: external writes from LuCI/SSH during a pending window are only detected at the next `update_lan` base_revision check; the rollback/finalize path does not yet re-check for external changes. Configuration is not locked against direct UCI writers. The first slice only covers `lan` static IPv4 + its DHCP pool/lease.

## Tests

```sh
UCODE=/path/to/ucode sh network/network-manager/tests/run.sh
```

137 offline checks pass: overview LAN/DHCP defaults/SSIDs/runtime addresses, 3 WAN entries, port ownership, runtime-unavailable degradation, and validation errors (revision, CIDR, prefix, public subnet, DHCP range/gateway conflicts, WAN overlap, lease, no-change). Mock UCI is read-only, so the valid update path is deliberately expected to fail safely there; actual apply/confirm/rollback is validated on the device.

## On-device verification (2026-12-21)

Target: FiberHome HG5585F CU (Airoha AN7581), dual MT7916AN, PonWrt snapshot. Device had `lan` on `br-lan`, `wan`/`wan6` on `pon0` (down), and `wan2` on `lan1` (up, lab upstream) before the test.

- Overview returns `lan 192.168.105.1/24`, DHCP effective 100–249/12h from defaults, two bound SSIDs (`default_radio0/1`), 3 WAN entries and 7 non-internal ports.
- Real API: DHCP pool 110–219/6h applied (`pending_confirm`), confirmed, then restored to 100–249/12h; a pending DHCP transaction was left to timeout and automatically restored; rpcd was restarted while a transaction was pending and `status` still showed it, then a rollback succeeded; a reboot during a pending transaction logged `boot: rolled back unconfirmed network transaction` and restored the original network/dhcp hashes.
- LAN IP change `192.168.105.1/24 → 192.168.105.2/24`: during trial, netifd reported both `192.168.105.2/24` and `192.168.105.1/24`; SSH via both addresses worked after the dropbear restart fix. Confirming removed `192.168.105.1`, `pending` became empty and task null; the original files were restored and the device rebooted to verify baseline hashes.
- UI r2: overview page, four-field edit dialog, pending banner with countdown and confirm/rollback buttons, confirmation notification and banner removal verified; rollback removed the banner and restored the previous DHCP values.
- Post-test restored `/etc/config/network` hash `ac9c861486f39b4d318d0a18156ddfdeb371f6563fa654b03cb51e6bbf57979c` and `/etc/config/dhcp` hash `7366aebb5bbce2ad5de84ae4559ad7d6566afcee8ab62b60686854903bb3254f`.
- WAN (r8/r3): `wan` (pon0, down) DHCP → static `203.0.113.2/24`, gateway `203.0.113.1`, DNS `1.1.1.1, 8.8.8.8`: pending → confirmed; unconfirmed static timeout restored DHCP. PPPoE with username and write-only password: pending; UCI had password (not printed), overview exposed only `has_password=true`; unconfirmed PPPoE timeout returned to the previous static snapshot. Then switched back to DHCP and confirmed. Restored original config files and rebooted to recover lab routing. Tests were run only on down `wan`, never active `wan2`; target has unrelated active `wan2` on lan1.

## Build

```sh
make package/network-manager/compile CONFIG_PACKAGE_network-manager=y V=s
```

Produces `network-manager-0.1.0-r7.apk`. The LuCI frontend is `luci-app-network-manager` in `cookie-packages-luci`; it depends on this package and uses only the `network.manager` ubus object.


## DHCPv4 开关、下发 DNS、地址预留与租约（r10/r4，2026-12-22）

- Overview adds `lan.dhcp.enabled`, `lan.dhcp.dns` (custom DHCP-advertised IPv4 DNS), `reservations[]` (`section,name,macs,ip`) and `leases[]` parsed from `/tmp/dhcp.leases`.
- `update_lan` extended with optional `dhcp_enabled` (`'1'`/`'0'`; empty keeps current) and write-only-disable-able DNS config (`dns_changed` + `dns`; empty clears). It preserves unrelated `dhcp_option` entries and writes only the `6,...` DNS option, `start`, `limit`, `leasetime` and `ignore`. Existing clients retain addresses when DHCPv4 is disabled; this does not alter IPv6 RA/DHCPv6.
- `save_reservation` creates/updates a named DHCP `host` section with one or more MACs (colon or dash input normalized, multicast/broadcast/all-zero rejected), IPv4 within the LAN subnet and not gateway/network/broadcast, optional ≤63-byte hostname without spaces, duplicate MAC/IP rejection, `no_change` detection. `delete_reservation` deletes an existing host section. Both use the same file-snapshot pending/watchdog/confirm/rollback flow as LAN/WAN, with `kind=reservation` and target = IP; the helper also verifies dnsmasq is running after reload.
- UI: main-network dialog adds “DHCPv4 服务器” checkbox and “DHCP 下发的 DNS”; the page adds a “DHCP 地址预留” CRUD table and a read-only “当前 DHCP 租约” table. The shared pending banner labels `地址预留 <IP>` tasks.

Offline suite: **64 passing** (adds DHCP switch/DNS validation, reservation overview, MAC/IP/name/duplicate validation, no-change, delete-not-found and safe write-path failure in mock).

On-device verification (2026-12-22, original backup then restored): baseline overview showed DHCP enabled, DNS `[]`, one real lease `192.168.105.172` for the test host; disabled DHCPv4 + set DNS `1.1.1.1,8.8.8.8` → pending → confirm; re-enabled + cleared DNS → confirm; added reservation `02:aa:bb:cc:dd:ee` at `192.168.105.60`, duplicate MAC rejected, updated to `192.168.105.61` and name `unit-test2`, deleted it; UI verified the new sections, dialog fields, add/confirm and delete/confirm flows; final task null. Restored original network/dhcp/firewall hashes (ac9c…/7366…/ea52…). Not verified: actual client obtaining the reserved address or DHCPv4-disabled renewal (configuration/API/UI validated).


## v2 first stage (r15/r7, 2026-12-22)

Addresses the feedback that the page was too tool-like and lacked interface/bridge editing:

- **New overview data**: `bridges[]` (section, name, configured ports, runtime members, STP, used_by) and `zones[]` (firewall zone names/networks); additional local networks expose zone, editable, DHCP settings; IPv6 configuration (`lan.ipv6`: enabled/prefix_len/ra/dhcpv6), runtime IPv6, WAN IPv6 addresses.
- **Network interface CRUD**: `save_local_network {section?, base_revision, name, device, ipaddr, dhcp_start, dhcp_end, leasetime, dhcp_enabled, dns, dns_changed, zone}` and `delete_local_network {section, base_revision}`. Extra local static interfaces are named UCI interface + DHCP sections; require an existing bridge not used by another interface, unique IPv4 subnet, DHCP pool validation, optional zone membership update; deleting removes interface/DHCP/zone membership and refuses main LAN/WAN or Wi-Fi-used interfaces. Firewall config is now included in `before.firewall`/`final.firewall` snapshots when a transaction touches it, and in config_revision.
- **Bridge CRUD**: `save_bridge {section?, base_revision, name, ports, stp}` and `delete_bridge {section, base_revision}`. Existing `br-lan` can be edited (e.g. free ports); create named bridge (1–15 chars) from physical ports that are not in another bridge or directly used by an interface (e.g. lan1/WAN2 rejected). `bridge_in_use` prevents deleting a bridge still assigned to an interface. Physical ports unlisted by netifd after leaving a bridge are recognized via sysfs `/sys/class/net/<port>`.
- **IPv6**: `update_lan_ipv6 {base_revision, enabled, prefix_len, ra, dhcpv6}` controls LAN `ip6assign`, `dhcp.lan.ra`, `dhcp.lan.dhcpv6`; disables all three when IPv6 is off. WAN6 state remains read-only.
- All new write methods use the durable pending/watchdog/confirm/rollback path (kinds `bridge`, `local_network`, `ipv6`); the existing WiFi/local/WAN/DHCP APIs remain.

Offline suite 87 passing (adds bridges/zones, bridge validation, local-network validation, IPv6 defaults/validation). Real-device (2026-12-22) verification:

- Started from baseline; edited `br-lan` ports to drop `lan6`; created `br-extra` with lan6; created local network `net2` on br-extra with 192.168.120.1/24, DHCP 100–199, zone lan; edited net2 to 192.168.121.1/24; deleted net2, deleted br-extra, restored br-lan ports. All applied via pending→confirm.
- IPv6: lane prefix 60→64 + DHCPv6 enabled; disabled IPv6 completely (ip6assign/ra/dhcpv6 removed/disabled); restored original prefix60/ra server/dhcpv6 disabled.
- UI r7: tabs (本地网络/WAN 上网/IPv6/网桥与端口), top quick “编辑主网络”, visible local network edit controls, add/edit/delete local network and bridge dialogs, IPv6 tab with WAN6 read-only status and LAN IPv6 switches. Real UI checks: tab switching, dialogs open (no page errors), creation/deletion APIs; screenshots stored.
- Still to come in v2: port role/VLAN UI, firewall zones/port-forwarding/DMZ, upstream DNS/DoH, external-change conflict protection, multi-WAN priority, plus full UI screenshot/verification after final polish.


## v2 completion (r29/r13, 2026-12-22)

The remaining network v2 capabilities are implemented and on-device verified:

- **Firewall zones**: `save_firewall_zone` / `delete_firewall_zone` manage zone name, member networks, input/output/forward policy (ACCEPT/REJECT/DROP), masq/mtu_fix and WAN forwarding. Built-in `lan`/`wan` cannot be deleted; zones with networks/redirects in use are protected. `overview.firewall` exposes zones, redirects and DMZ.
- **Port forwarding / DMZ**: `save_redirect` / `delete_redirect` create DNAT redirects from `wan` to a host inside the LAN subnet (TCP/UDP/both, single port or start-end range, internal port defaulting to external). `save_dmz` toggles a single all-ports IPv4 DMZ redirect named `nm_dmz`.
- **Upstream DNS / DoH**: `overview.dns` reports mode `auto|custom|doh`, servers, DoH endpoint/bootstrap, availability and instance count. `save_dns {mode, servers, doh_url, doh_bootstrap}`: custom writes dnsmasq `noresolv=1` + server list; DoH writes a single `https-dns-proxy` instance (`config main 'config'`, `config https-dns-proxy 'nm_doh'`, DNS URL, bootstrap, listen 127.0.0.1:5053), enables/starts it and lets the package manage dnsmasq. `dnsmasq`/`https-dns-proxy` service state is restored on rollback; DoH requires the `https-dns-proxy` package (installed on the test target from the device feed).
- **External-change protection**: transaction writes `expected.*` snapshots in `/etc/network-manager/pending`; helper detects on confirm finalize / rollback / boot when live network/dhcp/firewall/https-dns-proxy config differs from what this transaction left. It records `/etc/network-manager/conflict`, leaves the external live config untouched, and removes the pending task. Overview returns `conflict`; `clear_conflict` dismisses the notice. UI shows a warning banner.
- **Multi-WAN route priority**: WAN interfaces expose `metric`; `save_wan_metric {name, metric}` sets/deletes `network.<wan>.metric` (1–65535, lower preferred). Only interfaces in the `wan` firewall zone can be changed. This is route priority only, not mwan3 load balancing.
- **Port roles**: `save_port_role {port, base_revision, role}` with role `lan|wan|unassigned`. `lan` moves an unassigned port into the main LAN bridge; `wan` removes it from its bridge and creates an auto-managed `nmw_<port>` DHCP interface (zone wan, metric 30); `unassigned` removes it from bridge/auto WAN interface. Ports directly used by non-auto interfaces and last bridge ports are rejected. Sysfs fallback lists DSA ports after netifd drops them from `network.device status`.
- **VLAN sub-interfaces**: `save_vlan` / `delete_vlan` create 802.1Q devices (`config device`, `type 8021q`, `ifname`, `vid` 1–4094) only on physical ports not currently in a bridge or direct interface. They appear in overview `vlans` and can be selected as the device for extra local networks (`save_local_network`).
- **Snapshots**: helper copies `before/final/expected.doh` and syncs DoH enabled state on rollback/finalize/boot when a `.doh` snapshot is present; all firewall/DHCP/interface/write operations use the same durable confirm/rollback path.

Offline tests: **137 passed** (adds firewall zone/redirect/DMZ validation, DNS mode/DoH availability, WAN metric, port role, VLAN). On-device regression (all confirmed via pending→confirm):

- Firewall: created/updated/disabled/deleted TCP redirect; nftables showed the DNAT rule (`18081` then `18082`); custom testzone with/without WAN forwarding; DMZ `.250` on/off.
- DNS: `custom 1.1.1.1,8.8.8.8` -> confirm; back to `auto`; `doh https://cloudflare-dns.com/dns-query` -> confirm (one https-dns-proxy instance, pid alive, dnsmasq pointed at 127.0.0.1#5053); back to auto (DoH stopped, dnsmasq restored).
- Conflict: while a WAN metric transaction was pending, external `uci set network.globals.nm_conflict_probe=1; uci commit network`; confirm finalize refused to overwrite, left the external value and transaction's metric in live config, recorded `conflict`; `clear_conflict` worked.
- Port/VLAN: `lan6` LAN→unassigned; created `lan6.20` (lan6/8021Q/vid20); created local network `vlan20net` (192.168.130.1/24, DHCP/zone lan) on it; deleted local network/VLAN; restored lan6 to LAN. Final revision matched baseline `613eff…`.
- Final baseline after restoring original network/dhcp/firewall/https-dns-proxy files: hashes `ac9c…/7366…/ea52…`, DoH service disabled and not running, task null, conflict cleared. WiFi packages unchanged.

Known boundaries: DoH requires `https-dns-proxy` from the package feed; DNS custom/bootstrap fields accept IPv4 only; VLAN is a port 802.1Q sub-interface, not bridge-vlan filtering/switch port VLAN trunking; firewall rules and forwarding policies are not individually editable; DMZ is IPv4 all-ports; multi-WAN is metric-based default route priority, not policy routing/load balancing; external conflict leaves live config untouched (a LAN-IP trial alias may remain until manual restore) and UI only warns/clears the notice.

- Robustness: overview retries `network.interface dump` and `network.device status` briefly (3 attempts) when netifd is momentarily rebuilding after reload; prevents transient “网络运行状态不可用”/empty port ownership on first page load. Verified on target after installing r29: all six tabs render, zero page errors, final screenshot shows runtime status/populated bridges and port roles.
