# wifi-manager

Reusable Wi-Fi management backend for OpenWrt 25.12+. It exposes rpcd/ubus object `wifi.manager`; it does not install a web UI by itself. The active management interface is `luci-app-wifi-manager` in the separate `cookie-packages-luci` repository.

The earlier standalone Vue 3 / Admin One frontend (`wifi-manager-ui`) is no longer built or installed. It is kept in git branch `archive/admin-one-ui-r29` for reference. The backend remains UI-independent.

## Package

| Binary package | Contents | Dependencies |
| --- | --- | --- |
| `wifi-manager` | rpcd ucode backend at `/usr/share/rpcd/ucode/wifi.manager.uc`, validation, capabilities, transaction/rollback and driver verification | `rpcd`, `rpcd-mod-ucode`, `rpcd-mod-iwinfo`, `ucode-mod-{ubus,uci,fs,uloop,digest}` |

Install `luci-app-wifi-manager` from `cookie-packages-luci` for the LuCI pages and ACL. It depends on `wifi-manager` only, not on the archived UI package.

## Source layout

```text
backend/rpcd/ucode/wifi.manager.uc   backend methods and recovery logic
scripts/verify-readonly.sh           on-device read-only data collection helper
tests/                                offline ucode tests, mocks and fixtures
```

## Radio parameter model

The API now models the GL.iNet-style Radio fields explicitly instead of asking the caller to construct an `htmode` string:

| Field | Values | Notes |
| --- | --- | --- |
| `band` | `2g`, `5g` (read-only) | Physical Radio band; fixed by hardware/UCI |
| `mode` | `ax`, `ac`, `n`, `legacy` | UI labels are `11g/n/ax`, `11g/n`, `11g` on 2.4 GHz and `11a/n/ac/ax`, `11a/n/ac`, `11a/n`, `11a` on 5 GHz |
| `width` | `20`, `40`, `80`, `160` MHz | Allowed set depends on Radio, mode and channel flags; `legacy` supports 20 MHz only |
| `channel` | `auto` in read results, integer `0` in write requests meaning automatic, or `1–196` | `0` is the OpenWrt auto-channel convention; manual choices exclude restricted and DFS channels; auto lets the driver choose |

`radios` returns both the raw UCI-compatible `htmode` (or `null` for legacy) and the derived friendly fields:

```json
{
  "name": "radio0", "band": "2g", "channel": "1",
  "htmode": "HE20", "mode": "ax", "width": 20,
  "disabled": false, "runtime": { "up": true }
}
```

`capabilities {radio}` returns:

- `band`, `ifname`, `info` (redacted iwinfo data), `htmodes`, `hwmodes`;
- `modes`: `[{ "id": "ax", "label": "11g/n/ax", "widths": [20, 40] }, ...]` derived from the Radio's actual `info.htmodes`;
- `channels`: actual frequencies with `restricted`, `active`, `flags`, plus `dfs` classification;
- `txpowers` and `countries` accepted by the driver;
- `freqlist_error`, `txpowerlist_error`, `countrylist_error` if a driver query fails.

### Mode/width write mapping

| `mode` | `width` | UCI `option htmode` |
| --- | --- | --- |
| `ax` | 20 / 40 / 80 / 160 | `HE20` / `HE40` / `HE80` / `HE160` |
| `ac` | 20 / 40 / 80 / 160 | `VHT20` / `VHT40` / `VHT80` / `VHT160` |
| `n` | 20 / 40 | `HT20` / `HT40` |
| `legacy` | 20 | remove `option htmode` (hostapd `hw_mode=g` on 2.4 GHz, `hw_mode=a` on 5 GHz) |

`set_radio` accepts either the new `mode + width` pair or the legacy raw `htmode` argument, never both. `mode` and `width` must be submitted together. The legacy path is retained for compatibility/tests; the LuCI page uses `mode + width`.

Validation before writing:

- radio must exist;
- `channel=0` → auto; other channel values must be numeric integers in `1–196` and present in the Radio capability list;
- manual restricted channels return `channel_not_allowed`; newly selected DFS channels return `dfs_not_supported`; auto channel is allowed and lets the system select;
- `mode` must be supported by that Radio; `width` must be supported for the chosen mode;
- channel + mode/width combination must be allowed by channel flags (`invalid_channel_combination`);
- driver-supported TX power and country lists are checked;
- after applying, netifd runtime state and (for changed channel/TX power/country) iwinfo state are verified; unmatched values auto-rollback.

`radios.runtime.channel` is netifd's configured runtime field and can remain `auto`; the actual selected channel is available as `capabilities.info.channel` (and is displayed by the LuCI UI). Legacy removal of `htmode` was verified on hardware: hostapd has no `ieee80211n/ac/ax`, and `iwinfo` reports HT Mode `null`.

## API methods

Read-only:

| Method | Purpose |
| --- | --- |
| `capabilities {radio}` | Radio hardware capability, bands/modes/widths, channels, TX power and country lists |
| `radios` | Radio configuration plus `mode`, `width`, raw `htmode`, runtime and iwinfo device names |
| `interfaces` | `wifi-iface` config, runtime and Network eligibility |
| `networks` | Network list with `allow` / `deny` / `unknown` eligibility |
| `status` | Radio and interface runtime summary plus pending task (`phase`, `deadline`, `remaining`, `error`) |
| `_probe` | Diagnostic probe; secret fields are recursively replaced with `[redacted]` |

Writes and task lifecycle:

| Method | Purpose |
| --- | --- |
| `set_radio {name, base_revision, channel?, mode?, width?, htmode?, disabled?, txpower?, country?}` | Update Radio fields; channel `0` means auto; `mode+width` and raw `htmode` are mutually exclusive |
| `create_interface {base_revision, device, ssid, network, encryption, key, hidden, disabled}` | Create a named AP interface |
| `update_interface {section, base_revision, ...}` | Update an AP interface; blank key preserves existing password |
| `set_interface_enabled {section, base_revision, enabled}` | Enable/disable interface |
| `delete_interface {section, base_revision}` | Delete interface; the last configured interface cannot be deleted |
| `confirm {task}` | Keep applied configuration |
| `rollback {task}` | Restore the snapshot captured before the task |

Interface limits and validation: stable named sections (`wm_<time>_<n>`), 32-interface configuration cap, SSID 1–32 UTF-8 bytes without control characters, password 8–63 printable ASCII for encrypted modes, five encryption modes (`none`, `psk2`, `psk-mixed`, `sae-mixed`, `sae`), only existing eligible Networks, no enabling an interface on an administratively disabled Radio. Deleting the last configured interface is rejected.

Network association only accepts an existing Network judged eligible. This package does not create Bridge, VLAN, DHCP or firewall rules. Password fields are never returned; interfaces expose `key_present` only.

## Transaction semantics and limits

Every mutation:

1. checks the submitted SHA-256 `base_revision` against `/etc/config/wireless`;
2. validates request syntax and Radio/Network constraints, including driver capability preflight;
3. writes only managed UCI fields and commits;
4. calls `network reload`, checks netifd state, and for driver-visible changed fields checks `iwinfo`;
5. returns `pending_confirm` with a 60 second deadline and server-computed `remaining`;
6. keeps configuration only after confirmation; timeout or rollback restores the original file and reloads.

While a task is pending, other mutations return `busy`. If an external writer changes the configuration during a task, restore stops with `conflict` instead of overwriting that change. `confirm` validates the task id/deadline but does not currently compare the live revision with `written_revision`; external changes before confirm are a known gap.

The transaction snapshot and timer are in rpcd process memory only. rpcd restart, crash or power loss during an unconfirmed task loses the rollback timer/snapshot. Persistent journal and boot recovery are not yet implemented.

## Build

The repository contains no frontend assets and does not need Node.js:

```sh
make package/wifi-manager/compile V=s
```

Produces `wifi-manager-0.1.0-r31.apk` as a `noarch` package. The LuCI frontend is built in `cookie-packages-luci`.

## Offline tests

```sh
UCODE=/path/to/ucode sh tests/run.sh
```

The ucode interpreter must support `-L` and `-F`. Current suite: 78 passing checks covering read mapping, Network eligibility, Radio capabilities/mode widths, input validation, interface limits, redaction and degraded ubus behavior. `tests/fixtures/filogic-7981.json` is a generic dual-radio fixture; the target Airoha/MT7916AN validation used real device data.

## On-device verification

Target: FiberHome HG5585F CU (Airoha AN7581, aarch64 Cortex-A53), PonWrt snapshot with Linux 6.18.60, two MediaTek MT7916AN radios (2.4 GHz + 5 GHz), `wpa_supplicant`/`hostapd` package with HE support.

Verified during the parameter update:

- capabilities exposed mode choices `11g/n/ax`, `11g/n`, `11g` on radio0 and `11a/n/ac/ax`, `11a/n/ac`, `11a/n`, `11a` on radio1, with widths `20/40` and `20/40/80/160` respectively;
- `mode=n, width=40` wrote `HT40`; `mode=ax, width=80` wrote `HE80`; `mode=ac, width=80` wrote `VHT80`; `mode=ax, width=160` applied `HE160` (driver/hostapd confirmation via `iwinfo`/hostapd config);
- `mode=legacy, width=20` removed `option htmode`; hostapd ran `hw_mode=g` without `ieee80211n/ac/ax` on 2.4 GHz, and iwinfo reported no HT mode;
- `channel=0`/auto applied on both Radio0 and Radio1; the driver selected channel 8 on 2.4 GHz and channel 48 on 5 GHz, while configured value remained `auto`;
- invalid mode (`g`), invalid width (`30`), `legacy` width 40, unsupported per-radio width, conflicting `htmode` + `mode/width`, and missing pair fields returned structured errors; tests added.
- `mode=ax, width=160` on channel 36 produced active `HE160`; as with GL.iNet guidance, 160 MHz can occupy DFS spectrum even when a non-DFS primary channel is chosen.

Earlier device verification covered interface CRUD/rollback/confirmation, timeout auto-rollback, all five encryptions, SSID/key boundaries, hidden/disabled interfaces, stale revision conflict, busy exclusion, and restored config hash `35d4b624a120877e6ff70fd503ffe1f29322ae8036f83e461c1261c804604791`.

## Known gaps relative to GL.iNet / production

- Manual DFS channel selection is not supported; auto channel and width 160 can still result in DFS spectrum use.
- TX power is API-checked and read-only in the UI; changing it is driver-dependent (one attempt on MT7916AN rolled back when the driver did not reflect the value). No per-transmit-power UI control.
- Country/region is read-only in the UI.
- No randomized BSSID, per-band guest/IoT provisioning, VLAN/DHCP/firewall orchestration, QR code or channel scan/optimization UI yet.
- 6 GHz / EHT (Wi-Fi 7) is not modeled; current mode labels cover 2.4/5 GHz up to HE.
- Broadcast changes call global `network reload`, which can briefly disconnect wireless clients; the UI confirmation step protects accidental loss but 60 seconds may be short when reconnecting over Wi-Fi.
- No independent client-association/internet test; no 32-BSS hardware stress test.
- Backend is one `wifi.manager.uc` file (~2000 lines); split into modules and add persistent transaction tests as the next engineering step.
