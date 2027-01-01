# client-oui

The package contains only `/usr/share/client-manager/oui.tsv`. The checked-in
snapshot is the build input; neither building nor lookup requires a network
connection, Python or a separate database service.

## Provenance and redistribution

- IEEE Registration Authority [MA-L public listing](https://standards-oui.ieee.org/oui/oui.csv), retrieved 2027-01-01 UTC.
- CSV SHA-256: `c2bef28e6db05e220113dd3699d3817806079b9cc0fc57c215428b2c0d338788`
- TSV SHA-256: `d6398fb2f3a4e588704e94585ab993e7e5f3e42563370761490cf4c415aeb8af`
- 40,817 MA-L records, 40,814 distinct prefixes, 1,241,902 bytes of TSV.

The [Debian ieee-data copyright file](https://metadata.ftp-master.debian.org/changelogs/main/i/ieee-data/unstable_copyright)
classifies `oui.*` as public domain and records IEEE's statement: “IEEE does
not assert any copyright in the OUI Public Listing or attempt to restrict
distribution of the listing in any way.” IEEE encourages direct, regular
updates. The generator and OpenWrt recipe are MIT; they are not installed.

## Format

Sorted UTF-8 lines, LF terminated: six uppercase hexadecimal digits, one
literal tab, then the registered organization name. Whitespace in names is
collapsed. For shared assignments (`0001C8`, `080030`), distinct names are
sorted and joined with ` / `. Addresses are omitted. Example:

```text
000EC6	ASIX ELECTRONICS CORP.
```

This is a 24-bit registration lookup, not a device brand guarantee. It does
not resolve MA-M/MA-S suballocations or identify randomized local addresses.

## Reproduce or refresh (maintainer only)

From this directory, use Python 3.8+ and a local copy of the matching CSV:

```sh
python3 generate.py oui.csv c2bef28e6db05e220113dd3699d3817806079b9cc0fc57c215428b2c0d338788 > oui.new && cmp oui.new files/oui.tsv
```

The live URL changes. For a new snapshot, fetch over HTTPS, record and
verify its new digest and review the output before replacing the table:

```sh
curl -fLSs https://standards-oui.ieee.org/oui/oui.csv -o oui.csv
sha256sum oui.csv
python3 generate.py oui.csv "${SHA256:?Set SHA256 to the verified CSV digest}" > oui.new
wc -lc oui.new
sha256sum oui.new
diff -u files/oui.tsv oui.new | less
```

Set `SHA256` to the verified hex digest before running the generator. Only after successful
validation, move `oui.new` to `files/oui.tsv`, update the date, counts and
hashes above, and bump `PKG_RELEASE`. Retain the original CSV externally if
regeneration is needed. Do not add the raw CSV to the package.
