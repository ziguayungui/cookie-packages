# Network Manager (backend)

Standalone OpenWrt network management backend, independent from `wifi-manager`. It exposes the rpcd/ubus object `network.manager`; the UI is the separate `luci-app-network-manager` package.

## Package

- `network-manager` 0.1.0-r7 (`noarch`)
- Depends: `rpcd`, `rpcd-mod-ucode`, `ucode-mod-uci`, `ucode-mod-fs`, `ucode-mod-digest`
- Install path: `network/network-manager` in `cookie-packages`

## First vertical slice (0.1.0-r7)

Read-only:

- `status` → `{ ok, revision, task }` where `revision` hashes `/etc/config/network` + `/etc/config/dhcp`.
- `overview` → real UCI + netifd facts:
  - `lan`: editable main network card — IPv4 CIDR, interface/device, DHCP pool + lease, runtime IPv4 addresses, bound Wi-Fi SSIDs, bridge members;
  - `wan`: all interfaces in firewall zone `wan` with proto/device/up/IPv4/gateway/DNS;
  - `ports`: non-Wi-Fi/non-bridge/non-loopback netifd devices with link, speed, owner network and bridge;
  - `task`: persisted pending transaction summary, including old/new host and CIDR.

Writable in this slice (only main LAN `lan`, protocol `static`):

- `update_lan {base_revision, ipaddr, dhcp_start, dhcp_end, leasetime, timeout?}`:
  - validates IPv4 CIDR, RFC1918-only subnet, prefix 8–29;
  - validates DHCP range inside subnet, excludes router/network/broadcast, max 4096;
  - rejects overlap with other static interface subnets and runtime WAN/local addresses (e.g. `wan2` upstream subnet);
  - validates lease time and detects no-change;
  - updates UCI `network.lan.ipaddr` and `dhcp.lan.start/limit/leasetime`;
  - returns `pending_confirm` with a durable task id.
- `confirm {task}` / `rollback {task}`.

Not in this slice: WAN editing, guest/IoT network profiles, VLANs, firewall/port forwarding, IPv6 editing, DHCP reservations, external-change conflict detection during the pending window. Those remain for later slices.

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

31 offline checks pass: overview LAN/DHCP defaults/SSIDs/runtime addresses, 3 WAN entries, port ownership, runtime-unavailable degradation, and validation errors (revision, CIDR, prefix, public subnet, DHCP range/gateway conflicts, WAN overlap, lease, no-change). Mock UCI is read-only, so the valid update path is deliberately expected to fail safely there; actual apply/confirm/rollback is validated on the device.

## On-device verification (2026-12-21)

Target: FiberHome HG5585F CU (Airoha AN7581), dual MT7916AN, PonWrt snapshot. Device had `lan` on `br-lan`, `wan`/`wan6` on `pon0` (down), and `wan2` on `lan1` (up, lab upstream) before the test.

- Overview returns `lan 192.168.105.1/24`, DHCP effective 100–249/12h from defaults, two bound SSIDs (`default_radio0/1`), 3 WAN entries and 7 non-internal ports.
- Real API: DHCP pool 110–219/6h applied (`pending_confirm`), confirmed, then restored to 100–249/12h; a pending DHCP transaction was left to timeout and automatically restored; rpcd was restarted while a transaction was pending and `status` still showed it, then a rollback succeeded; a reboot during a pending transaction logged `boot: rolled back unconfirmed network transaction` and restored the original network/dhcp hashes.
- LAN IP change `192.168.105.1/24 → 192.168.105.2/24`: during trial, netifd reported both `192.168.105.2/24` and `192.168.105.1/24`; SSH via both addresses worked after the dropbear restart fix. Confirming removed `192.168.105.1`, `pending` became empty and task null; the original files were restored and the device rebooted to verify baseline hashes.
- UI r2: overview page, four-field edit dialog, pending banner with countdown and confirm/rollback buttons, confirmation notification and banner removal verified; rollback removed the banner and restored the previous DHCP values.
- Post-test restored `/etc/config/network` hash `ac9c861486f39b4d318d0a18156ddfdeb371f6563fa654b03cb51e6bbf57979c` and `/etc/config/dhcp` hash `7366aebb5bbce2ad5de84ae4559ad7d6566afcee8ab62b60686854903bb3254f`.

## Build

```sh
make package/network-manager/compile CONFIG_PACKAGE_network-manager=y V=s
```

Produces `network-manager-0.1.0-r7.apk`. The LuCI frontend is `luci-app-network-manager` in `cookie-packages-luci`; it depends on this package and uses only the `network.manager` ubus object.
