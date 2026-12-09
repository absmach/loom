#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Package reviewed legacy capture JSON as a sanitized, hash-bound replay corpus."""
import argparse
from pathlib import Path
from atomic_parity import export, read_json


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('capture', type=Path)
    p.add_argument('--output', type=Path, required=True)
    p.add_argument('--replacements', type=Path, help='Private JSON literal replacement map; never copied to output')
    a = p.parse_args()
    print(export(a.capture, a.output, read_json(a.replacements) if a.replacements else {}))


if __name__ == '__main__': main()
