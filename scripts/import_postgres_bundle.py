#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Stage and project a verified legacy archive into an inactive PostgreSQL target."""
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
          'lock_timeout', 'invalid_configuration_or_input', 'staging_failed', 'incomplete_staging',
          'unsupported_archive_atom', 'unsupported_native_value', 'invalid_source_record',
          'invalid_reference', 'invalid_counter', 'projection_conflict', 'corrupt_projection',
          'invalid_projection_phase', 'incomplete_projection', 'incompatible_projection_schema', 'invalid_semantics',
          'unsupported_semantics', 'verification_limit', 'identity_mismatch', 'invalid_definition',
          'invalid_task_graph', 'inconsistent_status', 'receipt_binding_mismatch', 'invalid_history',
          'invalid_retry_certificate', 'invalid_revision', 'invalid_activity', 'invalid_result_binding',
          'invalid_source_contract', 'semantic_digest_mismatch', 'invalid_digest',
          'unresolved_host_state', 'unsupported_host_migration', 'invalid_host_state',
          'host_projection_conflict', 'host_authority_mismatch', 'host_policy_mismatch',
          'host_authority_denied', 'invalid_host_signature', 'invalid_host_evidence',
          'missing_host_evidence', 'unsupported_host_operation', 'schedules_not_paused',
          'public_view_mismatch', 'public_view_unavailable', 'host_authority_expired',
          'cutover_not_quiescent', 'rollback_boundary_crossed', 'incomplete_host_migration',
          'incompatible_completion_schema'}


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


PHASES = ('projects', 'tasks', 'executions', 'events', 'notifications', 'cost_ledger', 'activity',
          'bulk_commands', 'capacity_controls', 'workflow_schedules', 'schedule_commands',
          'schedule_occurrences', 'counters')


def project(bundle, migration_id, expected_sha256, stop_after=None):
    verified = verify(Path(bundle), expected_sha256)
    completed = 0
    progress = call('projection-status', migration_id)
    if stop_after == 0:
        return progress
    for phase in PHASES:
        for number in range(verified['chunks']):
            progress = call('project', migration_id, expected_sha256, phase, number)
            completed += 1
            if stop_after is not None and completed >= stop_after:
                return progress
    if not progress['projection_complete']:
        raise RuntimeError('incomplete_projection')
    return progress


def preflight(bundle, migration_id, expected_sha256):
    checked = verify(Path(bundle), expected_sha256)
    totals = dict(core_records=0, original_import_receipts=0, host_rows=0)
    for number in range(checked['chunks']):
        result = call('verify', migration_id, expected_sha256, number)
        for key in totals:
            totals[key] += result[key]
    return dict(totals, checked_chunks=checked['chunks'], manifest_sha256=expected_sha256,
                engine_preflight='passed', state='importing', activation_ready=False,
                host_authority='pending', public_view_comparison='pending',
                host_migrations_required=checked['host_migrations_required'])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    sub.add_parser('install', help='Explicitly install the admin-only staging schema')
    sub.add_parser('install-projection', help='Explicitly install the admin-only projection extension')
    sub.add_parser('install-completion', help='Install the reviewed dashboard migration extension')
    for verb in ('host', 'verify-final', 'activate', 'abort'):
        cmd = sub.add_parser(verb, help='Offline dashboard migration completion: ' + verb)
        cmd.add_argument('bundle', type=Path)
        cmd.add_argument('--migration-id', required=True)
        cmd.add_argument('--expected-sha256', required=True)
        cmd.add_argument('--authority', type=Path, required=True)
        cmd.add_argument('--authority-sha256', required=True)
    completed = sub.add_parser('completion-status', help='Resolve activation receipt without reusing expired authority')
    completed.add_argument('--migration-id', required=True)
    completed.add_argument('--expected-sha256', required=True)
    inspect = sub.add_parser('projection-status')
    inspect.add_argument('--migration-id', required=True)
    status = sub.add_parser('status')
    status.add_argument('--migration-id', required=True)
    load = sub.add_parser('stage', help='Verify and stage, or resume the identical archive')
    load.add_argument('bundle', type=Path)
    load.add_argument('--migration-id', required=True)
    load.add_argument('--expected-sha256', required=True)
    load.add_argument('--stop-after', type=int, help='Stop after this many chunk boundaries (0 registers only)')
    projection = sub.add_parser('project', help='Project staged records into inactive native SQL tables')
    projection.add_argument('bundle', type=Path)
    projection.add_argument('--migration-id', required=True)
    projection.add_argument('--expected-sha256', required=True)
    projection.add_argument('--stop-after', type=int, help='Stop after this many phase/chunk boundaries')
    audit = sub.add_parser('verify', help='Read-only engine preflight; never authorizes activation')
    audit.add_argument('bundle', type=Path)
    audit.add_argument('--migration-id', required=True)
    audit.add_argument('--expected-sha256', required=True)
    args = parser.parse_args()
    try:
        if args.command in ('install', 'install-projection', 'install-completion'):
            result = call(args.command)
        elif args.command == 'completion-status':
            result = call(args.command, args.migration_id, args.expected_sha256)
        elif args.command in ('status', 'projection-status'):
            result = call(args.command, args.migration_id)
        elif args.command in ('host', 'verify-final', 'activate', 'abort'):
            verify(args.bundle, args.expected_sha256)
            result = call(args.command, args.migration_id, args.expected_sha256,
                          args.authority.resolve(), args.authority_sha256)
        elif args.command == 'verify':
            result = preflight(args.bundle, args.migration_id, args.expected_sha256)
        else:
            if args.stop_after is not None and args.stop_after < 0:
                parser.error('--stop-after must be nonnegative')
            operation = project if args.command == 'project' else stage
            result = operation(args.bundle, args.migration_id, args.expected_sha256, args.stop_after)
        print(json.dumps(result, sort_keys=True))
    except RuntimeError as exc:
        code = str(exc) if str(exc) in ERRORS else 'staging_failed'
        parser.exit(1, f'Staging failed: {code}. Preserve the bundle and target; inspect status before retrying.\n')
    except Exception:
        # No exception repr: malformed metadata may contain private source values.
        parser.exit(1, 'Staging failed. Preserve the bundle and target; inspect status before retrying.\n')


if __name__ == '__main__':
    main()
