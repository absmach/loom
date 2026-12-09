#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Build Loom's immutable IANA offset periods using tzcode zdump and Python zoneinfo.
Run explicitly when reviewing a tzdb update; normal builds need neither tool.
"""
import argparse
import datetime as dt
import gzip
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import zoneinfo

ROOT = Path(__file__).resolve().parents[1]
END = 7258118400  # 2200-01-01 UTC, exclusive


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--zoneinfo', type=Path, default=Path('/usr/share/zoneinfo'))
    parser.add_argument('--output', type=Path, default=ROOT / 'apps/loom_core/priv/timezones.json.gz')
    args = parser.parse_args()
    source = args.zoneinfo.resolve()
    version = (source / 'tzdata.zi').read_text().splitlines()[0].split()[-1]
    zoneinfo.reset_tzpath([str(source)])
    # Names/aliases come from the source, never the host-local timezone symlink.
    names = sorted({line.split()[1] if line.startswith('Z ') else line.split()[2]
                    for line in (source / 'tzdata.zi').read_text().splitlines()
                    if line.startswith(('Z ', 'L '))})
    env = dict(os.environ, LC_ALL='C', TZDIR=str(source))
    output = subprocess.check_output(['zdump', '-V', '-c', '1970,2200', *names], env=env, text=True)
    zones = {}
    for name in names:
        tz = zoneinfo.ZoneInfo(name)
        offset = int(dt.datetime.fromtimestamp(0, dt.timezone.utc).astimezone(tz).utcoffset().total_seconds())
        zones[name] = [[0, offset * 1000]]
    for line in output.splitlines():
        match = re.fullmatch(r'(\S+)\s+(.+ \d{4}) UT = .* gmtoff=(-?\d+)', line)
        if not match:
            # zdump can print unrepresentable ancient boundaries; they are out of range.
            continue
        name, stamp, offset = match.groups()
        instant = int(dt.datetime.strptime(stamp, '%a %b %d %H:%M:%S %Y').replace(tzinfo=dt.timezone.utc).timestamp())
        if 0 <= instant < END and int(offset) * 1000 != zones[name][-1][1]:
            zones[name].append([instant * 1000, int(offset) * 1000])
    # Cross-check every extracted boundary against a separate TZif implementation.
    for name, transitions in zones.items():
        tz = zoneinfo.ZoneInfo(name)
        for i, (start, offset) in enumerate(transitions):
            actual = dt.datetime.fromtimestamp(start // 1000, dt.timezone.utc).astimezone(tz)
            assert int(actual.utcoffset().total_seconds()) * 1000 == offset, (name, start)
            if i:
                before = dt.datetime.fromtimestamp(start // 1000 - 1, dt.timezone.utc).astimezone(tz)
                assert int(before.utcoffset().total_seconds()) * 1000 == transitions[i-1][1], (name, start)
    data = json.dumps({'version': version, 'end': END * 1000, 'zones': zones}, sort_keys=True, separators=(',', ':')).encode()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(gzip.compress(data, mtime=0))
    print(json.dumps({'version': version, 'zones': len(zones), 'transitions': sum(map(len, zones.values())),
                      'sha256': hashlib.sha256(data).hexdigest(), 'compressed_bytes': args.output.stat().st_size}))


if __name__ == '__main__':
    main()
