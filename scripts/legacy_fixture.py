# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Read the reviewed synthetic legacy fixtures without Erlang or Mnesia.

The checked-in catalog is the trust anchor, not a seal read from an input archive.
Keys in this corpus are PUBLIC TEST KEYS and must never configure a deployment.
"""
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import stat
import time
import zipfile

from legacy_bundle import verify

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / 'tools/legacy_mnesia_export/fixtures'


def sha256(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def materialize(destination):
    catalog = json.loads((FIXTURES / 'catalog.json').read_text())
    assert catalog['format'] == 1 and catalog['synthetic'] is True
    archive = FIXTURES / 'fixtures.zip'
    assert sha256(archive) == catalog['archive_sha256'], 'Frozen fixture archive changed'
    destination = Path(destination)
    destination.mkdir(mode=0o700, parents=True, exist_ok=False)
    with zipfile.ZipFile(archive) as bundle:
        names = bundle.namelist()
        assert len(names) == len(set(names)) and set(names) == set(catalog['files'])
        for name in names:
            path = PurePosixPath(name)
            assert not path.is_absolute() and '..' not in path.parts
            info = bundle.getinfo(name)
            entry = catalog['files'][name]
            assert stat.S_ISREG(info.external_attr >> 16) and info.file_size == entry['bytes'] <= 128 * 1024 * 1024
            target = destination.joinpath(*path.parts)
            target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            with bundle.open(info) as source, open(target, 'xb', opener=lambda p, flags: os.open(p, flags, 0o600)) as output:
                while chunk := source.read(1024 * 1024):
                    output.write(chunk)
            assert sha256(target) == entry['sha256'], 'Frozen fixture file changed'
    for name, entry in catalog['variants'].items():
        result = verify(destination / name / 'bundle', entry['manifest_sha256'])
        assert result['source_sha256'] == entry['source_sha256']
    return catalog


def authority(root, variant, *, ttl_seconds=3600):
    """Mint a fresh TEST declaration for this isolated, verified fixture copy only."""
    root = Path(root)
    catalog = json.loads((FIXTURES / 'catalog.json').read_text())
    assert variant in ('migration', 'migration-signature', 'migration-schedule')
    assert 0 < ttl_seconds <= 3600
    directory = root / variant
    for name in ('authority.json', 'receipt.key'):
        assert sha256(directory/name) == catalog['files'][variant+'/'+name]['sha256']
    declaration = json.loads((directory/'authority.json').read_text())
    assert declaration['expires_at_unix_ms'] == 0
    assert declaration['manifest_sha256'] == catalog['variants'][variant]['manifest_sha256']
    key = directory/'receipt.key'
    assert sha256(key) == declaration['receipt_key_sha256']
    declaration.update(receipt_key_file=str(key.resolve()), expires_at_unix_ms=int(time.time()*1000)+ttl_seconds*1000)
    target = directory/'test-authority.json'
    with open(target, 'x', opener=lambda p, flags: os.open(p, flags, 0o600)) as output:
        output.write(json.dumps(declaration, sort_keys=True)+'\n')
    return target, sha256(target)


def assert_unchanged(root, catalog):
    """Prove qualification did not alter any frozen input, including its oracles."""
    for name, entry in catalog['files'].items():
        assert sha256(Path(root) / name) == entry['sha256'], name
