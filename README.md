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

| Source directory | Binary packages | Purpose |
| --- | --- | --- |
| `network/wifi-manager` | `wifi-manager`, `wifi-manager-ui` | Wi-Fi management API and standalone web UI |

Each package directory carries its own README, source, tests and build rules. Product and firmware documentation lives outside this package repository.

## License

MIT unless a package states otherwise. Individual packages retain their own third-party notices and licenses.
