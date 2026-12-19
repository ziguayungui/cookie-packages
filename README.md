# cookie-packages

Reusable OpenWrt packages from the Cookie project.

## Feed

Development:

```sh
echo 'src-git cookie https://github.com/ziguayungui/cookie-packages.git;main' >> feeds.conf.default
./scripts/feeds update cookie
./scripts/feeds install -a -p cookie
```

Release builds should pin a tag or commit instead of following `main`.

## Packages

| Source directory | Binary packages | Purpose |
| --- | --- | --- |
| `network/cookie-wifi` | `cookie-wifi`, `cookie-wifi-ui` | Wi-Fi management API and standalone web UI |

Each package directory carries its own README, source, tests and build rules. Product and firmware documentation lives in the Cookie firmware repository.

## License

MIT unless a package states otherwise. Individual packages retain their own third-party notices and licenses.
