# SPDX-License-Identifier: MIT
"""Convert local IEEE MA-L or paired MA-M/MA-S CSVs to sorted UTF-8 TSV."""

import argparse
import csv
import hashlib
import io
import re
import sys
from collections import defaultdict
from pathlib import Path


def read_registry(path, digest, expected, width, minimum):
    raw = path.read_bytes()
    if hashlib.sha256(raw).hexdigest() != digest:
        raise ValueError(f'{path}: source SHA-256 mismatch')
    rows = csv.reader(io.StringIO(raw.decode('utf-8-sig'), newline=''), strict=True)
    if next(rows, None) != ['Registry', 'Assignment', 'Organization Name', 'Organization Address']:
        raise ValueError(f'{path}: unexpected IEEE CSV header')

    vendors = defaultdict(set)
    for registry, prefix, name, _ in rows:
        name = ' '.join(name.split())
        if (registry != expected or len(prefix) != width or not re.fullmatch('[0-9A-F]+', prefix)
                or not name or re.search(r'[\x00-\x1f\x7f-\x9f]', name)):
            raise ValueError(f'{path}: invalid {expected} record at line {rows.line_num}')
        vendors[prefix].add(name)
    if len(vendors) < minimum:
        raise ValueError(f'{path}: possibly incomplete {expected} registry')
    return vendors


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('csv', type=Path, help='MA-L CSV, or MA-M CSV with --extra')
    parser.add_argument('sha256', help='expected SHA-256 digest of the first CSV')
    parser.add_argument('--extra', nargs=2, metavar=('MA_S_CSV', 'MA_S_SHA256'),
                        help='produce MA-M and MA-S together instead of MA-L')
    args = parser.parse_args()
    try:
        if args.extra:
            vendors = read_registry(args.csv, args.sha256, 'MA-M', 7, 5000)
            vendors.update(read_registry(Path(args.extra[0]), args.extra[1], 'MA-S', 9, 5000))
        else:
            vendors = read_registry(args.csv, args.sha256, 'MA-L', 6, 40000)
    except (ValueError, csv.Error, OSError) as exc:
        parser.error(str(exc))
    for prefix, names in sorted(vendors.items()):
        line = prefix + '\t' + ' / '.join(sorted(names)) + '\n'
        sys.stdout.buffer.write(line.encode('utf-8'))


if __name__ == '__main__':
    main()
