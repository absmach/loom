#!/usr/bin/env python3
"""Stage a verified legacy archive in a fresh PostgreSQL target; never activate it."""
import argparse
import json
from pathlib import Path
import subprocess

from legacy_bundle import verify, MAX_MANIFEST

ROOT = Path(__file__).resolve().parents[1]
ENTRY = ROOT / 'tools/postgres_import/stage.escript'
ERRORS = {'commit_unknown', 'import_conflict', 'chunk_mismatch', 'chunk_conflict',
          'corrupt_staging', 'target_not_empty', 'target_changed', 'import_not_found',
          'forbidden', 'incompatible_staging_schema', 'insecure_staging_schema',
          'invalid_manifest', 'unsupported_manifest', 'manifest_mismatch', 'invalid_chunk',
          'invalid_import_or_unavailable', 'postgres_unavailable', 'statement_timeout',
          'lock_timeout', 'invalid_configuration_or_input', 'staging_failed', 'incomplete_staging'}


def call(*args):
    result = subprocess.run(['escript', str(ENTRY), *map(str, args)], cwd=ROOT,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=150)
    if result.returncode:
        # The native adapter exposes allowlisted error codes, never driver details.
        try:
            code = json.loads(result.stderr)['error']
        except (ValueError, KeyError, TypeError):
            code = 'staging_failed'
        raise RuntimeError(code if code in ERRORS else 'staging_failed')
    return json.loads(result.stdout)


def stage(bundle, migration_id, expected_sha256, stop_after=None):
    bundle = Path(bundle)
    # Reverify the entire archive on every resume, before any target mutation.
    verified = verify(bundle, expected_sha256)
    progress = call('register', migration_id, bundle / 'manifest.json', expected_sha256)
    if stop_after == 0:
        return progress
    with (bundle / 'manifest.json').open('rb') as stream:
        manifest = json.loads(stream.read(MAX_MANIFEST + 1))
    for number, chunk in enumerate(manifest['chunks']):
        # Paths are fixed by the verified format; the server independently checks
        # each chunk's digest against its registered immutable manifest.
        progress = call('chunk', migration_id, number, bundle / f'chunk-{number:06d}.jsonl')
        if stop_after is not None and number + 1 >= stop_after:
            return progress
    if progress['staged_rows'] != verified['rows'] or progress['staged_chunks'] != verified['chunks']:
        raise RuntimeError('incomplete_staging')
    return progress


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    sub.add_parser('install', help='Explicitly install the admin-only staging schema')
    status = sub.add_parser('status')
    status.add_argument('--migration-id', required=True)
    load = sub.add_parser('stage', help='Verify and stage, or resume the identical archive')
    load.add_argument('bundle', type=Path)
    load.add_argument('--migration-id', required=True)
    load.add_argument('--expected-sha256', required=True)
    load.add_argument('--stop-after', type=int, help='Stop after this many chunk boundaries (0 registers only)')
    args = parser.parse_args()
    try:
        if args.command == 'install':
            result = call('install')
        elif args.command == 'status':
            result = call('status', args.migration_id)
        else:
            if args.stop_after is not None and args.stop_after < 0:
                parser.error('--stop-after must be nonnegative')
            result = stage(args.bundle, args.migration_id, args.expected_sha256, args.stop_after)
        print(json.dumps(result, sort_keys=True))
    except RuntimeError as exc:
        code = str(exc) if str(exc) in ERRORS else 'staging_failed'
        parser.exit(1, f'Staging failed: {code}. Preserve the bundle and target; inspect status before retrying.\n')
    except Exception:
        # No exception repr: malformed metadata may contain private source values.
        parser.exit(1, 'Staging failed. Preserve the bundle and target; inspect status before retrying.\n')


if __name__ == '__main__':
    main()
