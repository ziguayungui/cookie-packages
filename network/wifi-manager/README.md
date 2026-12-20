# wifi-manager

Reusable Wi-Fi management packages for OpenWrt. The backend is exposed through rpcd/ubus as `wifi.manager`. The bundled standalone UI is built with Vue 3 and the MIT-licensed Admin One template; it does not depend on LuCI.

## Packages

| Binary package | Contents | Dependencies |
| --- | --- | --- |
| `wifi-manager` | rpcd ucode backend, ubus object `wifi.manager`, configuration transaction and recovery | `rpcd`, `rpcd-mod-ucode`, `rpcd-mod-iwinfo`, `ucode-mod-{ubus,uci,fs,uloop,digest}` |
| `wifi-manager-ui` | Static Admin One based SPA at `/wifi-manager/` and ACL for the UI | `wifi-manager`, `uhttpd` |

Install `wifi-manager` alone when another frontend owns the UI and permissions. Install `wifi-manager-ui` for the bundled management interface. Native LuCI pages and ACL are maintained separately in `cookie-packages-luci`.

## Source layout

```text
backend/rpcd/ucode/wifi.manager.uc   backend methods and recovery logic
frontend/                             Vue 3 + Admin One source, package-lock and Vite config
web/                                  production build installed as /www/wifi-manager/
acl/wifi-manager.json                ACL role installed by wifi-manager-ui
scripts/verify-readonly.sh           on-device read-only verification helper
tests/                                offline ucode tests, mocks and fixtures
```

## Standalone UI

Open `http://<router>/wifi-manager/`. The UI has three views:

- **概览** — radios, hardware, runtime state, interface count and connected stations;
- **Radio 配置** — channel, channel width/modulation and enable/disable;
- **Wi-Fi 接口** — list, create, edit, enable/disable and delete AP interfaces, including SSID, password, encryption, hidden flag and Network association.

The login form uses the router's rpcd session (`root` by default). If the router has no root password set, rpcd accepts a login for root regardless of the submitted password — set a root password before exposing the router to an untrusted network. The session token is kept in `sessionStorage`, never `localStorage`.

Every configuration mutation:

1. checks the submitted SHA-256 `base_revision` against `/etc/config/wireless`;
2. validates the operation and rejects ineligible Networks;
3. writes only the managed UCI fields and commits;
4. calls `network reload`, verifies the netifd runtime state and uses iwinfo to verify changed channel, power and country values against the driver;
5. returns `pending_confirm` with a 60 second deadline and a server-computed `remaining` value;
6. keeps the new configuration only after confirmation. Timeout or explicit rollback restores the original file and reloads the network.

While a task is pending, other mutations are rejected as busy. If an external writer changes the configuration during a transaction, restore stops with a `conflict` result instead of overwriting that change. The recovery state is in the rpcd process; a rpcd restart during an unconfirmed task does not retain the in-memory rollback timer.

The standalone UI validates SSID bytes/control characters, password range and ASCII, allowed Network membership and radio/channel/mode choices before submission. Server-side validation errors, including stale-revision conflicts, are shown inside the open dialog. The countdown uses the server-provided `remaining` value and is not affected by browser clock skew.

## API

Read-only methods:

| Method | Purpose |
| --- | --- |
| `capabilities {radio}` | iwinfo info, hardware name, HT modes, channels (with restricted/DFS flags), supported TX power values and country codes |
| `radios` | Radio configuration, runtime and iwinfo device names |
| `interfaces` | `wifi-iface` configuration, runtime and Network eligibility |
| `networks` | Network list with `allow` / `deny` / `unknown` eligibility |
| `status` | Radio and interface runtime summary plus pending task (`phase`, `deadline`, `remaining`, `error`) |
| `_probe` | Diagnostic probe; secret fields are recursively replaced with `[redacted]` |

Mutation and task methods:

| Method | Purpose |
| --- | --- |
| `set_radio {base_revision, name, channel?, htmode?, disabled?, txpower?, country?}` | Update Radio configuration |
| `create_interface {base_revision, device, ssid, network, encryption, key, hidden, disabled}` | Create a named AP interface |
| `update_interface {section, base_revision, ...}` | Update an AP interface; blank key preserves the existing password |
| `set_interface_enabled {section, base_revision, enabled}` | Enable or disable an AP interface |
| `delete_interface {section, base_revision}` | Delete an AP interface; the last interface cannot be deleted |
| `confirm {task}` | Keep the applied configuration |
| `rollback {task}` | Restore the configuration captured before the task |

Before writing, `set_radio` validates the radio/channel/HT-mode combination against `capabilities`, rejects restricted or newly selected DFS channels, and validates TX power and country against the driver lists. `create_interface`/`update_interface` validate SSID bytes, encryption, password, radio state and Network eligibility; at most 32 configured Wi-Fi interfaces are allowed. Creating/enabling an interface on an administratively disabled Radio is rejected with `radio_disabled`. The last remaining Wi-Fi interface cannot be deleted.

Network association only accepts an existing Network judged eligible. This package does not create Bridge, VLAN, DHCP or firewall rules. Password fields are never returned; interfaces expose `key_present` only. `set_radio` optionally accepts `txpower` and `country`; both are validated against driver lists and post-apply driver state. If a driver accepts the UCI value but does not reflect it (observed for TX power on this MT7916AN unit), the task fails with `apply_failed`, sets `rolled_back: true`, and restores the previous configuration.

## Build

The repository includes the production `web/` assets, so building the OpenWrt package does not require Node.js:

```sh
make package/wifi-manager/compile V=s
make package/wifi-manager-ui/compile V=s
```

Rebuild the frontend from source with Node 20.19+ or 22.12+:

```sh
cd frontend
npm ci
npm run build
cd ..
rm -rf web && cp -a frontend/dist web
```

The 25.12 build produces `wifi-manager-0.1.0-r29.apk` and `wifi-manager-ui-0.1.0-r29.apk` as `noarch` packages.

## Offline tests

```sh
UCODE=/path/to/ucode sh tests/run.sh
```

The ucode interpreter must support `-L` and `-F`. Stubs cover `fs`, `uci`, `ubus`, `uloop` and `digest`. The suite currently has 66 checks for read mapping, Network eligibility, radio capabilities, input validation (including radio/channel/mode/power/country/interface-limit/last-interface guards), probe redaction and unavailable-subsystem behavior.

## On-device verification

The real-device verification was run on FiberHome HG5585F CU (Airoha AN7581, aarch64 Cortex-A53), PonWrt snapshot with Linux 6.18.60 and two MediaTek MT7916AN radios. Read endpoints returned real `radio0` (2g / channel 1 / HE20) and `radio1` (5g / channel 36 / HE80) state. The final verification pass covered:

- 39 invalid/edge API cases across every read/write method (missing radios/sections, SSID byte lengths and control characters, key length/ASCII, encryption, Network allow/deny, channel/HT mode/DFS/restricted channel, TX power, country, revision, unknown task, missing boolean);
- valid interface creates at SSID 32-byte and password 8/63-character boundaries, UTF-8 SSIDs, all five encryption modes (`none`, `psk2`, `psk-mixed`, `sae-mixed`, `sae`), hidden/disabled creation, enable, rollback and cleanup;
- Radio channel change and iwinfo-verified revert, driver-verified country change/revert, disabled-radio capability refusal, re-enable, busy rejection while pending, TX power acceptance/rollback behavior, and auto-timeout rollback;
- through both the standalone UI and native LuCI page: empty/multibyte/control SSID errors, short/long/non-ASCII password errors, only-allowed Network options, pending state/disabled controls/countdown based on server `remaining`, stale-revision conflict shown in the open dialog, blank-password keep, disable/enable, delete rollback and confirmation, open/hidden/disabled interface creation, Radio channel selection and Radio disable/enable checkboxes, and a full 60-second timeout that removed the temporary interface, restored the original revision and cleared the task.

Configuration was restored to the original wireless setup (SHA-256 `35d4b624a120877e6ff70fd503ffe1f29322ae8036f83e461c1261c804604791`) after testing.

`scripts/verify-readonly.sh` remains available for collecting raw ubus/UCI output without changing configuration. It writes to `/tmp/wifi-manager-verify/` and does not read wireless keys.

## Constraints and known limits

- Native LuCI pages are implemented in `cookie-packages-luci` and call the same `wifi.manager` API/session. The standalone Admin One UI remains the default product interface.
- Radio channel, bandwidth and enable/disable are editable in both UIs. TX power and country are API-supported optional fields, validated and post-verified, but shown as read-only driver information in the current UIs; a driver that ignores a TX-power change causes `apply_failed` with automatic rollback.
- The standalone UI has a non-blocking Chromium console hint about password-form username autofill; it does not affect validation or requests. The hidden username field is present but Chromium still emits this verbose diagnostic in some versions. (Known low-priority polish.)
- `revision` is SHA-256 of `/etc/config/wireless`. The rollback snapshot is held only in rpcd memory while a task is pending; reboot/rpcd-restart recovery is not yet implemented.
- Interface creation uses stable named UCI sections (`wm_<time>_<n>`). UCI `section` is the association key; `ifname` is runtime-only.
- `ubus.defer()` returns `null` without invoking its callback when an object is unavailable. The backend converts this into structured failure results.
- rpcd `reload` does not replace an already-loaded ucode plugin; package scripts restart rpcd on install/upgrade/removal.
- In ucode, `type(true)` is `bool` and `type(1)` is `int`; rpcd Boolean arguments may arrive as int8 and are normalized by the backend.
