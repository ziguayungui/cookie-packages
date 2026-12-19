# cookie-wifi

Reusable Wi-Fi management packages for OpenWrt. The backend is exposed through
rpcd/ubus as `cookie.wifi`; the standalone web UI does not depend on LuCI.

**Current stage: read-only.** No write API is installed, so these packages do not
modify wireless configuration.

## Packages

| Binary package | Contents | Dependencies |
| --- | --- | --- |
| `cookie-wifi` | `rpcd` ucode backend, ubus object `cookie.wifi` | `rpcd`, `rpcd-mod-ucode`, `rpcd-mod-iwinfo`, `ucode-mod-{ubus,uci,fs}` |
| `cookie-wifi-ui` | Static self-check page at `/cookie-wifi/` and minimal read-only ACL | `cookie-wifi`, `uhttpd` |

Install `cookie-wifi` alone when another frontend or project owns the UI and
permissions. Install `cookie-wifi-ui` to get the bundled page and ACL.

## Source layout

```text
backend/rpcd/ucode/cookie.wifi.uc   backend methods
web/index.html                     static page (not the final UI)
acl/cookie-wifi.json               ACL role installed by cookie-wifi-ui
scripts/verify-readonly.sh         on-device read-only verification
tests/                             offline ucode tests and fixtures
```

## API

All methods are read-only and take no arguments:

| Method | Purpose |
| --- | --- |
| `_probe` | Raw probe for field verification during bring-up |
| `radios` | Radio configuration, runtime and iwinfo devices |
| `interfaces` | `wifi-iface` configuration, runtime and Network eligibility |
| `networks` | Network list with `allow` / `deny` / `unknown` eligibility |
| `status` | Radio and interface runtime summary |

Secrets are not returned: `key_present` only reports whether a key is configured.

## Build (OpenWrt SDK or buildroot, 25.12+)

Select the packages (e.g. `CONFIG_PACKAGE_cookie-wifi=y` and
`CONFIG_PACKAGE_cookie-wifi-ui=y`), then build:

```sh
make package/cookie-wifi/compile V=s
make package/cookie-wifi-ui/compile V=s
```

The 25.12 build produces `cookie-wifi-0.1.0-r1.apk` and
`cookie-wifi-ui-0.1.0-r1.apk` as `noarch` packages.

Target images supplied by the maintainers use OpenWrt 25.12 and APK; verify the
package output with the matching target SDK. No Node.js runtime is needed on
the device or build host for this current static self-check page.

## Offline tests

The ucode interpreter must support `-L` and `-F`:

```sh
UCODE=/path/to/ucode sh tests/run.sh
```

Tests use stubs for `fs`, `uci` and `ubus`, with a dual-band dual-radio fixture.
They cover section-to-runtime mapping, Network eligibility and degraded behavior
when `network.wireless status` is unavailable.

## On-device read-only verification

```sh
scp scripts/verify-readonly.sh root@<device>:/tmp/
ssh root@<device> 'sh /tmp/verify-readonly.sh'
```

Output goes to `/tmp/wifi-manager-verify/`. The script is read-only and does not
read wireless keys.

## Constraints and known limits

- OpenWrt 25.12 interfaces have been reviewed at the source level only; the
  target hardware must still provide the runtime evidence.
- `ifname` is a runtime value. UCI `section` is the reliable association key.
- `revision` is currently `size+mtime`; it must be replaced before a write path
  is enabled.
- In ucode, `for (let x in array)` iterates values, not indexes. Errors use
  `die()` rather than `throw`.
- The bundled page is a bring-up self-check, not the final frontend.
