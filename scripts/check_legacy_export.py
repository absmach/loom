#!/usr/bin/env python3
"""Qualify the pinned offline exporter using only a disposable Mnesia backup."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from check_d3_release import source_digest
from legacy_bundle import verify, InvalidBundle, parse, tagged

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / 'examples/dashboard_host'
EXPORTER = ROOT / 'tools/legacy_mnesia_export/export.escript'
TRANSFORM = ROOT / 'scripts/fixtures/legacy_backup.escript'


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(mode=0o700, parents=True, exist_ok=False)
    report = {'result': 'running', 'phase': 'PG-5 offline export', 'steps': [],
              'source_sha256': source_digest(), 'exporter_sha256': digest(EXPORTER),
              'revision': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip()}

    def save():
        (output / 'report.json').write_text(json.dumps(report, indent=2) + '\n')

    def run(name, args, expected=0, cwd=ROOT, env=None):
        print('START', name, flush=True)
        result = subprocess.run(args, cwd=cwd, env=env, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, timeout=120)
        (output / (name + '.log')).write_bytes(result.stdout)
        if result.returncode != expected:
            raise RuntimeError(name + ' failed; see its retained log')
        report['steps'].append(name)
        save()
        print('PASS ', name, flush=True)

    def reject(name, function):
        try:
            function()
        except (ValueError, KeyError, TypeError, OSError):
            report['steps'].append(name)
            save()
        else:
            raise RuntimeError(name + ' was accepted')

    save()
    try:
        with tempfile.TemporaryDirectory(prefix='loom-legacy-export-') as scratch:
            scratch = Path(scratch)
            fixture = scratch / 'fixture'
            fixture.mkdir()
            (fixture / '.restore-fixture').write_text('disposable restore qualification\n')
            env = {k: v for k, v in os.environ.items() if not k.startswith('LOOM_')}
            env.update(MIX_ENV='dev', PHX_SERVER='false', LOOM_STORAGE='mnesia',
                       LOOM_MNESIA_DIR=str(fixture / 'source'), LOOM_RESTORE_FIXTURE_ROOT=str(fixture))
            run('source-backup', ['mix', 'run', '--no-start', 'scripts/qualify_restore.exs', 'backup'], cwd=HOST, env=env)
            source = fixture / 'host.backup'
            before = digest(source)
            hosts = {name: 'dashboard-fixture-v1' for name in ('dashboard_host_drafts',
                'dashboard_host_effect_receipts', 'dashboard_host_remote_submissions', 'restore_fixture_host_settings')}
            hosts_path = scratch / 'hosts.json'
            hosts_path.write_text(json.dumps(hosts))

            def export(name, source=source, expected=0, host_file=hosts_path):
                bundle = scratch / name
                run(name, ['escript', str(EXPORTER), str(source), str(bundle), str(host_file)], expected)
                if expected:
                    assert not (bundle / 'manifest.sha256').exists(), 'Rejected export published a seal'
                return bundle

            bundle = export('real-host')
            seal = (bundle / 'manifest.sha256').read_text()
            report['bundle'] = verify(bundle, seal)
            run('exact-roundtrip', ['escript', str(ROOT / 'scripts/fixtures/legacy_roundtrip.escript'), str(source), str(bundle)])
            report['manifest_sha256'] = seal
            assert report['bundle']['instances'] == 2
            assert report['bundle']['host_migrations_required'] == 4
            assert not report['bundle']['activation_ready']
            second = export('repeat')
            assert (second / 'manifest.sha256').read_text() == seal
            assert digest(source) == before
            # Ship no source data in the public evidence directory.
            (output / 'bundle-summary.json').write_text(json.dumps(report['bundle'], indent=2) + '\n')
            run('reader-cli', [sys.executable, str(ROOT / 'scripts/legacy_bundle.py'), str(bundle), '--expected-sha256', seal])
            run('output-exists', ['escript', str(EXPORTER), str(source), str(bundle), str(hosts_path)], expected=1)
            assert verify(bundle, seal) == report['bundle']
            empty_hosts = scratch / 'empty-hosts.json'
            empty_hosts.write_text('{}')
            export('unclassified-host', expected=1, host_file=empty_hosts)
            missing_hosts = scratch / 'missing-hosts.json'
            missing_hosts.write_text(json.dumps(dict(hosts, absent_host_table='missing-v1')))
            export('missing-host', expected=1, host_file=missing_hosts)
            export('partial-host-backup', fixture / 'host.backup.partial', expected=1)
            for mode in ('old-schema', 'low-counter', 'orphan-counter', 'missing-ready',
                         'bad-layout', 'bad-namespace', 'unknown-logical', 'executable', 'duplicate', 'types'):
                transformed = scratch / (mode + '.backup')
                run(mode + '-fixture', ['escript', str(TRANSFORM), mode, str(source), str(transformed)])
                invalid = mode not in ('types', 'duplicate')
                result = export(mode, transformed, expected=1 if invalid else 0)
                if mode == 'duplicate':
                    # Catch SQLite's duplicate-key rejection through the production CLI.
                    run('duplicate-rejected', [sys.executable, str(ROOT / 'scripts/legacy_bundle.py'), str(result),
                        '--expected-sha256', (result / 'manifest.sha256').read_text()], expected=1)
                elif mode == 'types':
                    typed = verify(result, (result / 'manifest.sha256').read_text())
                    run('types-roundtrip', ['escript', str(ROOT / 'scripts/fixtures/legacy_roundtrip.escript'), str(transformed), str(result)])
                    assert typed['rows'] == report['bundle']['rows'] + 1
                    found = False
                    for chunk in result.glob('chunk-*.jsonl'):
                        for line in chunk.open('rb'):
                            if b'archive_types' in line:
                                row = parse(line)[1][1]
                                pairs = {json.dumps(k): v for _, (k, v) in row[2][1]}
                                assert pairs[json.dumps(['a', 'bytes'])] == ['b', 'AP+AAA==']
                                assert pairs[json.dumps(['a', 'big'])] == ['z', str(1 << 100)]
                                assert pairs[json.dumps(['a', 'atom'])] == ['a', 'undefined']
                                assert pairs[json.dumps(['b', 'YXRvbQ=='])] == ['a', 'null']
                                found = True
                    assert found
            corrupt_source = scratch / 'broken.backup'
            corrupt_source.write_bytes(b'not a backup')
            export('corrupt-backup', corrupt_source, expected=1)
            reject('wrong-trusted-seal', lambda: verify(bundle, '0' * 64))
            reject('unknown-codec-tag', lambda: tagged(['pid', 'unsafe']))
            reject('duplicate-map-key', lambda: tagged(['m', [
                ['t', [['f', '1.0'], ['i', 1]]], ['t', [['f', '1.00'], ['i', 2]]]]]))
            reject('excessive-json-depth', lambda: parse(b'[' * 151 + b'0' + b']' * 151))
            for mode in ('chunk-corrupt', 'chunk-missing', 'manifest-corrupt', 'unsealed', 'symlink', 'extra-file'):
                altered = scratch / mode
                shutil.copytree(bundle, altered)
                chunk = sorted(altered.glob('chunk-*'))[0]
                if mode == 'chunk-corrupt':
                    chunk.write_bytes(chunk.read_bytes().replace(b'loom-legacy-term-v1', b'loom-legacy-term-v0', 1))
                elif mode == 'chunk-missing':
                    chunk.unlink()
                elif mode == 'manifest-corrupt':
                    with (altered / 'manifest.json').open('ab') as stream:
                        stream.write(b' ')
                elif mode == 'unsealed':
                    (altered / 'manifest.sha256').unlink()
                elif mode == 'symlink':
                    chunk.unlink()
                    chunk.symlink_to(bundle / chunk.name)
                elif mode == 'extra-file':
                    (altered / 'unexpected').write_text('untracked data')
                reject(mode, lambda: verify(altered, seal))
            assert digest(source) == before
        assert source_digest() == report['source_sha256'], 'Source changed during qualification'
        assert digest(EXPORTER) == report['exporter_sha256'], 'Exporter changed during qualification'
        report['result'] = 'passed'
    except Exception:
        report['result'] = 'failed'
        raise
    finally:
        save()
    print('Offline export qualification passed:', output / 'report.json')


if __name__ == '__main__':
    main()
