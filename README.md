# OpenWrt Packages

A collection of reusable OpenWrt packages for OpenWrt-based firmware projects.

## Feed

Development:

```sh
echo 'src-git custom_packages https://github.com/ziguayungui/cookie-packages.git;main' >> feeds.conf.default
./scripts/feeds update custom_packages
./scripts/feeds install -a -p custom_packages
```

Release builds should pin a tag or commit instead of following `main`.

## Packages

| Source directory | Binary package | Purpose |
| --- | --- | --- |
| `network/wifi-manager` | `wifi-manager` | Wi-Fi management backend exposed through rpcd/ubus as `wifi.manager` |
| `network/network-manager` | `network-manager` | Standalone network management backend (`network.manager`): overview + main LAN/DHCP editing with durable commit-confirm |
| `network/client-manager` | `client-manager` | LAN client inventory, editable local profiles and throttled appearance history (`client.manager`); reservations remain owned by `network.manager` |
| `network/client-oui` | `client-oui` | Offline IEEE MA-L network adapter registration data |

The corresponding LuCI apps are `luci-app-wifi-manager`, `luci-app-network-manager` and `luci-app-client-manager` in `cookie-packages-luci` and run inside LuCI. The earlier standalone Admin One UI (`wifi-manager-ui`) is no longer delivered; its source is preserved on branch `archive/admin-one-ui-r29`.

Each package directory carries its own README, source, tests and build rules. Product and firmware documentation lives outside this package repository.

## License

MIT unless a package states otherwise. Individual packages retain their own third-party notices and licenses.
