# SPDX-License-Identifier: MIT
"""Convert a local IEEE MA-L CSV to deterministic UTF-8 TSV on stdout."""

import argparse
import csv
import hashlib
import io
import re
import sys
from collections import defaultdict
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('csv', type=Path)
    parser.add_argument('sha256', help='expected digest of the source CSV')
    args = parser.parse_args()
    raw = args.csv.read_bytes()
    if hashlib.sha256(raw).hexdigest() != args.sha256:
        parser.error('source SHA-256 mismatch')
    rows = csv.reader(io.StringIO(raw.decode('utf-8-sig'), newline=''), strict=True)
    if next(rows, None) != ['Registry', 'Assignment', 'Organization Name', 'Organization Address']:
        parser.error('unexpected IEEE CSV header')

    vendors = defaultdict(set)
    for registry, prefix, name, _ in rows:
        name = ' '.join(name.split())
        if (registry != 'MA-L' or not re.fullmatch('[0-9A-F]{6}', prefix)
                or not name or re.search(r'[\x00-\x1f\x7f-\x9f]', name)):
            parser.error(f'invalid MA-L record at line {rows.line_num}')
        vendors[prefix].add(name)
    if len(vendors) < 40000:
        parser.error('possibly incomplete registry')
    for prefix, names in sorted(vendors.items()):
        line = prefix + '\t' + ' / '.join(sorted(names)) + '\n'
        sys.stdout.buffer.write(line.encode('utf-8'))


if __name__ == '__main__':
    main()
