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
| `channel` | `auto` in read results, integer `0` in write requests meaning automatic, or `1–196` | `0` is the OpenWrt auto-channel convention; restricted channels are rejected; DFS channels are selectable with a warning and require a valid regulatory domain; auto lets the driver choose |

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
- `max_ap_interfaces` (per-Radio configured interface cap), `driver_max_ap_interfaces` (raw wiphy value), `max_ap_interfaces_source` (`driver` or `fallback`);
- `txpowers` and `countries` accepted by the driver, plus `country_names` (code → name from iwinfo);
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
- manual restricted channels return `channel_not_allowed`;
- DFS-labelled channels are allowed for explicit selection; the UI warns that a valid country and possibly radar/CAC handling are required; auto channel is allowed and lets the system select;
- `country=00` is accepted as the driver-default marker only when no explicit country is configured; explicitly setting `00` over an existing country is rejected (`invalid_country_for_radio`) because hostapd rejects literal `00` as `country_code`;
- `mode` must be supported by that Radio; `width` must be supported for the chosen mode;
- channel + mode/width combination must be allowed by channel flags (`invalid_channel_combination`);
- driver-supported TX power and country lists are checked;
- after applying, netifd runtime state and iwinfo channel/TX power/country values are verified; changed channel/mode/country additionally requires the AP to reach hostapd `status=ENABLED`; otherwise the mutation auto-rolls back with `apply_failed`.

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
| `set_radio {name, base_revision, channel?, mode?, width?, htmode?, disabled?, txpower?, country?}` | Update Radio fields; channel `0` means auto; `mode+width` and raw `htmode` are mutually exclusive; optional `txpower` and `country` are checked against driver lists and post-apply state |
| `create_interface {base_revision, device, ssid, network, encryption, key, hidden, disabled}` | Create a named AP interface |
| `update_interface {section, base_revision, ...}` | Update an AP interface; blank key preserves existing password |
| `set_interface_enabled {section, base_revision, enabled}` | Enable/disable interface |
| `delete_interface {section, base_revision}` | Delete interface; the last configured interface cannot be deleted |
| `confirm {task}` | Keep applied configuration |
| `rollback {task}` | Restore the snapshot captured before the task |

Interface limits and validation: stable named sections (`wm_<time>_<n>`), **per-Radio cap of 16 configured WiFi interfaces** (including disabled interfaces), SSID 1–32 UTF-8 bytes without control characters, password 8–63 printable ASCII for encrypted modes, five encryption modes (`none`, `psk2`, `psk-mixed`, `sae-mixed`, `sae`), only existing eligible Networks, no enabling an interface on an administratively disabled Radio. Deleting the last configured interface is rejected. Changing an interface's Radio via `update_interface` also respects the destination Radio's limit.

The per-Radio cap is obtained from the wiphy interface combinations: the target `iw phy phyN info` reports `#{ AP, mesh point } <= 16`, `#{ managed } <= 19`, `total <= 19`, so API returns `max_ap_interfaces=16` with `max_ap_interfaces_source='driver'` for both radios. The backend parses this through `/usr/sbin/iw phy <phy> info` (package now depends on `iw`); if the query fails it falls back to the product cap 16. The effective cap is `min(wiphy AP/mesh limit, 16)`, cached per Radio when `capabilities` is requested; if a driver reports a lower cap and capabilities has been queried, creation/migration uses that lower value. 16 includes all configured AP interfaces on the Radio whether enabled or disabled.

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

Produces `wifi-manager-0.1.0-r35.apk` as a `noarch` package. The LuCI frontend is built in `cookie-packages-luci`.

## Offline tests

```sh
UCODE=/path/to/ucode sh tests/run.sh
```

The ucode interpreter must support `-L` and `-F`. Current suite: 89 passing checks covering read mapping, Network eligibility, Radio capabilities/mode widths, input validation, per-Radio interface limits, scan normalization, redaction and degraded ubus behavior. `tests/fixtures/filogic-7981.json` is a generic dual-radio fixture; the target Airoha/MT7916AN validation used real device data.

## On-device verification

Target: FiberHome HG5585F CU (Airoha AN7581, aarch64 Cortex-A53), PonWrt snapshot with Linux 6.18.60, two MediaTek MT7916AN radios (2.4 GHz + 5 GHz), `wpa_supplicant`/`hostapd` package with HE support.

Verified during the parameter update:

- capabilities exposed mode choices `11g/n/ax`, `11g/n`, `11g` on radio0 and `11a/n/ac/ax`, `11a/n/ac`, `11a/n`, `11a` on radio1, with widths `20/40` and `20/40/80/160` respectively;
- `mode=n, width=40` wrote `HT40`; `mode=ax, width=80` wrote `HE80`; `mode=ac, width=80` wrote `VHT80`; `mode=ax, width=160` applied `HE160` (driver/hostapd confirmation via `iwinfo`/hostapd config);
- `mode=legacy, width=20` removed `option htmode`; hostapd ran `hw_mode=g` without `ieee80211n/ac/ax` on 2.4 GHz, and iwinfo reported no HT mode;
- `channel=0`/auto applied on both Radio0 and Radio1; the driver selected channel 8 on 2.4 GHz and channel 48 on 5 GHz, while configured value remained `auto`;
- invalid mode (`g`), invalid width (`30`), `legacy` width 40, unsupported per-radio width, conflicting `htmode` + `mode/width`, and missing pair fields returned structured errors; tests added.
- `mode=ax, width=160` on channel 36 produced active `HE160`; as with GL.iNet guidance, 160 MHz can occupy DFS spectrum even when a non-DFS primary channel is chosen.

Per-Radio SSID limit verification on the target (2026-12-21):

- Both MT7916AN wiphys report `#{ AP, mesh point } <= 16`, `total <= 19`, `#channels <= 1`; `capabilities` returned `max_ap_interfaces=16`, `driver_max_ap_interfaces=16`, `max_ap_interfaces_source=driver` for radio0 and radio1.
- Created 15 additional disabled temporary interfaces on radio0 through the real API (1 existing + 15 = 16 each confirmed). The 17th create and moving `default_radio1` to the full radio0 both returned `interface_limit` mentioning the 16 cap. Then temporarily filled radio1 to 16.
- LuCI showed `SSID / 接口数量 16 / 16` on radio0, the New Wi-Fi Interface dialog disabled the full radio0 option (`16/16（已满）`) and defaulted to radio1 (`1/16`). When both radios were at 16, the New button was disabled. Tests then restored the original config.

Advanced-feature verification on the same target:

- TX power: UI offers the driver `txpowerlist` values (0–20 dBm in world domain, up to 24 dBm after setting a country); selecting 10 dBm and then 20 dBm was applied, confirmed, and read back as actual `iwinfo.txpower` 10/20 on radio0.
- Country: 247 country codes with names returned; setting `US` changed driver country to `US`; channel 52 (DFS) with `US` reached hostapd `ENABLED` and confirmed; with default world country the same DFS selection failed in the hostapd verification and rolled back cleanly after about 10 s.
- Country default: explicit `00` over an existing country is rejected; the UI only displays `00 · 驱动默认（世界）` when the Radio has no explicit country. Removing an already-set country and reloading may leave the driver regulatory domain at its previous value until reboot; the UI does not offer switching back to 00 once a country is set.
- Scan: `scan_nearby radio0` returned 54 real neighbor BSSIDs in ~1.4 s, with per-channel counts; `radio1` scan returned 5 results. The LuCI scan dialog shows neighbor APs, candidate channels, weighted overlap/co-signal scores and recommends the lowest-score non-DFS channel for the current width; "采用推荐信道" pre-fills the Radio form.
- DFS/CAC limitation: on this target with `US`/`CN`, DFS channels 52+ reached `ENABLED` immediately (no long CAC wait observed); the backend waits up to ~9 s for hostapd `ENABLED`. On platform/regulatory combinations that require a longer CAC, the current synchronous request model would roll back instead of waiting through full CAC.

Earlier device verification covered interface CRUD/rollback/confirmation, timeout auto-rollback, all five encryptions, SSID/key boundaries, hidden/disabled interfaces, stale revision conflict, busy exclusion, and restored config hash `35d4b624a120877e6ff70fd503ffe1f29322ae8036f83e461c1261c804604791`.

## Known gaps relative to GL.iNet / production

- DFS selection is available with a warning, but the synchronous apply path waits only about 9 s for hostapd `ENABLED`; longer real-world CAC waits need an async apply state machine. DFS depends on a valid country/regulatory domain.
- TX power and country are editable in the UI and post-verified. TX power behavior remains driver-dependent; if the driver does not reflect the selected value, the task rolls back. Country cannot be returned to world-default `00` through the UI once an explicit country was set (hostapd rejects literal `00`; regulatory domain may persist until reboot).
- Channel scan/optimization is a user-triggered `iwinfo scan` with a heuristic score (spectrum overlap × signal weight for the current width). Scanning the active AP interface can briefly disturb wireless; no background scan or automatic channel application.
- No randomized BSSID, per-band guest/IoT provisioning, VLAN/DHCP/firewall orchestration or QR code yet.
- 6 GHz / EHT (Wi-Fi 7) is not modeled; current mode labels cover 2.4/5 GHz up to HE.
- Broadcast changes call global `network reload`, which can briefly disconnect wireless clients; the UI confirmation step protects accidental loss but 60 seconds may be short when reconnecting over Wi-Fi.
- No independent client-association/internet test; no simultaneous 16-BSS-per-Radio throughput/airtime stress test. The 16 cap is enforced in configuration and comes from the wiphy interface-combination declaration.
- Backend is one `wifi.manager.uc` file (~2000 lines); split into modules and add persistent transaction tests as the next engineering step.
