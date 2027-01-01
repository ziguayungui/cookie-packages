# client-oui

The package installs two checked-in UTF-8 tables under `/usr/share/client-manager/`:

- `oui.tsv`: MA-L (24 bits), 40,814 prefixes, 1,241,902 bytes.
- `oui-extra.tsv`: MA-M (28 bits) and MA-S (36 bits), 14,150 prefixes, 463,231 bytes.

Neither building nor lookup requires network access, Python or a database service.

## Provenance and redistribution

IEEE Registration Authority public listings retrieved 2027-01-01 UTC:

| Source | Records | SHA-256 of original CSV |
| --- | ---: | --- |
| [MA-L](https://standards-oui.ieee.org/oui/oui.csv) | 40,817 | `c2bef28e6db05e220113dd3699d3817806079b9cc0fc57c215428b2c0d338788` |
| [MA-M](https://standards-oui.ieee.org/oui28/mam.csv) | 6,773 | `43f1e5d326bf3c53f168f992c8dd5fb5791229f1846cc24dba17757334fb7a43` |
| [MA-S](https://standards-oui.ieee.org/oui36/oui36.csv) | 7,377 | `668bbdeb66f237291ee20707cdd40169fe4e4e5168ecf58e9dc66072959767d5` |

The [Debian ieee-data copyright file](https://metadata.ftp-master.debian.org/changelogs/main/i/ieee-data/unstable_copyright)
classifies `oui.*`, `mam.*` and `oui36.*` as public domain and records IEEE's
statement: “IEEE does not assert any copyright in the OUI Public Listing or
attempt to restrict distribution of the listing in any way.” IEEE encourages
direct, regular updates. The generator and OpenWrt recipe are MIT; they are
not installed.

## Format and lookup

Each table is sorted by prefix, one LF-terminated record per prefix: 6, 7 or
9 uppercase hexadecimal digits, one literal tab, then the registered name.
Whitespace in names is collapsed. For shared assignments (`0001C8`, `080030`),
distinct names are sorted and joined with ` / `. Addresses are omitted.

```text
000EC6	ASIX ELECTRONICS CORP.
C85CE27	SYNERGY SYSTEMS AND SOLUTIONS
8C1F64AFA	DATA ELECTRONIC DEVICES, INC
```

Prefer the longest matching prefix: 9 then 7 digits in the extra table, then
6 in the base table. The registration does not guarantee a device brand or
identify randomized local addresses.

## Reproduce or refresh (maintainer only)

From this directory, use Python 3.8+ and local copies of the matching CSVs.
Each table can be regenerated independently. Check the output against the
shipped files before replacing anything:

```sh
L=c2bef28e6db05e220113dd3699d3817806079b9cc0fc57c215428b2c0d338788
M=43f1e5d326bf3c53f168f992c8dd5fb5791229f1846cc24dba17757334fb7a43
S=668bbdeb66f237291ee20707cdd40169fe4e4e5168ecf58e9dc66072959767d5
python3 generate.py oui.csv "$L" > oui.new && cmp oui.new files/oui.tsv
python3 generate.py mam.csv "$M" --extra oui36.csv "$S" > oui-extra.new && cmp oui-extra.new files/oui-extra.tsv
sha256sum -c <<'EOF'
d6398fb2f3a4e588704e94585ab993e7e5f3e42563370761490cf4c415aeb8af  files/oui.tsv
0a6bdbd773a0d0c7a6cc5992b0fda79078f3dbed07412cd7e66d55867a55f5bb  files/oui-extra.tsv
EOF
```

The live URLs change. To refresh, download over HTTPS:

```sh
curl -fLSs https://standards-oui.ieee.org/oui/oui.csv -o oui.csv
curl -fLSs https://standards-oui.ieee.org/oui28/mam.csv -o mam.csv
curl -fLSs https://standards-oui.ieee.org/oui36/oui36.csv -o oui36.csv
sha256sum oui.csv mam.csv oui36.csv
```

Verify the new source digests, use them for `L`, `M`, `S` above, and rerun the
corresponding generator commands. For updates replace `cmp` with `diff -u`
and review differences. Check `wc -lc` and `sha256sum` on the new tables.
Only after successful generation and review, replace the corresponding TSVs,
update the date, counts and hashes here, and bump `PKG_RELEASE`. Retain raw
CSVs externally for regeneration; do not add them to the package.
