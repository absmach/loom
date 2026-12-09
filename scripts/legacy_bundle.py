#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Verify an offline legacy bundle without Mnesia, native code, or atom creation."""
import argparse
import base64
import hashlib
import json
import math
from pathlib import Path
import re
import sqlite3
import stat
import tempfile

FORMAT = 'loom-mnesia-export-v1'
CODEC = 'loom-legacy-term-v1'
LEGACY_REVISION = 'adaa9f7c77dd732fc5bd2808b8b987811c61882c'
MAX_ROW = 64 * 1024 * 1024
MAX_MANIFEST = 8 * 1024 * 1024
LAYOUTS = {
    'loom_scoped_records': ('loom_scoped_record', ['key', 'namespace', 'value'], 'set'),
    'loom_scoped_counters': ('loom_scoped_counter', ['key', 'value'], 'set'),
    'loom_scoped_schemas': ('loom_scoped_schema', ['key', 'version'], 'set'),
    'loom_workflow_index': ('loom_workflow_index', ['key', 'value'], 'ordered_set'),
    'loom_execution_index': ('loom_execution_index', ['key', 'value'], 'ordered_set'),
    'loom_finish_index': ('loom_finish_index', ['key', 'value'], 'ordered_set'),
    'loom_import_receipts': ('loom_import_receipt', ['instance_id', 'digest', 'receipt'], 'set'),
}
LOGICAL = dict(projects=('project', 6), tasks=('task', 11), executions=('execution', 13),
               events=('event', 7), notifications=('notification', 10),
               cost_ledger=('cost_ledger_entry', 3), activity=('activity', 3),
               bulk_commands=('bulk_command', 3), capacity_controls=('capacity_control', 3),
               workflow_schedules=('workflow_schedule', 3), schedule_commands=('schedule_command', 3),
               schedule_occurrences=('schedule_occurrence', 3))


class InvalidBundle(ValueError):
    pass


def require(ok):
    if not ok:
        raise InvalidBundle('Invalid or unsupported legacy bundle')


def canonical(value):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'), sort_keys=True).encode()


def key_signature(node, ordered=False):
    tag, data = node
    if tag == 'm':
        return ['m', sorted(((key_signature(pair[1][0], ordered), key_signature(pair[1][1], ordered))
                            for pair in data), key=canonical)]
    if tag in ('l', 't'):
        return [tag, [key_signature(child, ordered) for child in data]]
    if tag == 'f':
        numerator, denominator = float(data).as_integer_ratio()
        return ['number' if ordered else 'float', str(numerator), str(denominator)]
    if ordered and tag in ('i', 'z'):
        return ['number', str(data), '1']
    return node


def integer(value, low=0, high=9007199254740991):
    require(type(value) is int and low <= value <= high)
    return value


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result)
        result[key] = value
    return result


def parse(raw):
    # Bound syntax nesting before the JSON parser allocates nested objects.
    depth = 0
    quoted = escaped = False
    for char in raw:
        if quoted:
            if escaped:
                escaped = False
            elif char == 92:
                escaped = True
            elif char == 34:
                quoted = False
        elif char == 34:
            quoted = True
        elif char in (91, 123):
            depth += 1
            require(depth <= 150)
        elif char in (93, 125):
            depth -= 1
            require(depth >= 0)
    require(depth == 0 and not quoted)
    return json.loads(raw, object_pairs_hook=unique_object,
                      parse_constant=lambda _: require(False))


def regular(path, limit):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_size <= limit)
    return info.st_size


def tagged(node):
    pending = [(node, 0)]
    count = 0
    while pending:
        value, depth = pending.pop()
        count += 1
        require(depth <= 64 and count <= 4000000)
        require(isinstance(value, list) and len(value) == 2)
        tag, data = value
        if tag == 'b':
            require(isinstance(data, str))
            raw = base64.b64decode(data, validate=True)
            require(base64.b64encode(raw).decode() == data)
        elif tag == 'a':
            require(isinstance(data, str) and len(data) <= 255)
        elif tag == 'i':
            integer(data, -9007199254740991)
        elif tag == 'z':
            require(isinstance(data, str) and len(data) <= 1024 and re.fullmatch('-?[1-9][0-9]*', data))
            require(abs(int(data)) > 9007199254740991)
        elif tag == 'f':
            require(isinstance(data, str) and len(data) <= 32 and math.isfinite(float(data)))
        elif tag in ('t', 'l', 'm'):
            require(isinstance(data, list))
            if tag == 'm':
                keys = set()
                for pair in data:
                    require(isinstance(pair, list) and len(pair) == 2 and pair[0] == 't'
                            and isinstance(pair[1], list) and len(pair[1]) == 2)
                    key = canonical(key_signature(pair[1][0]))
                    require(key not in keys)
                    keys.add(key)
            pending.extend((child, depth + 1) for child in data)
        else:
            require(False)


def value(node, tag):
    require(isinstance(node, list) and len(node) == 2 and node[0] == tag)
    return node[1]


def identity(node):
    raw = base64.b64decode(value(node, 'b'), validate=True)
    require(0 < len(raw) <= 256)
    return base64.b64encode(raw).decode()


def verify(directory, expected_sha256):
    """Return verified metadata; the expected digest must come from a trusted channel.

    This checks archive integrity/layout, not workflow relationships, host migration
    completion or execution readiness. No returned value authorizes activation.
    """
    require(isinstance(expected_sha256, str) and re.fullmatch('[0-9a-f]{64}', expected_sha256))
    directory = Path(directory)
    require(stat.S_ISDIR(directory.lstat().st_mode))
    regular(directory / 'manifest.json', MAX_MANIFEST)
    with (directory / 'manifest.json').open('rb') as stream:
        raw = stream.read(MAX_MANIFEST + 1)
    require(len(raw) <= MAX_MANIFEST)
    digest = hashlib.sha256(raw).hexdigest()
    require(digest == expected_sha256)
    regular(directory / 'manifest.sha256', 64)
    with (directory / 'manifest.sha256').open('rb') as stream:
        require(stream.read(65) == digest.encode())
    manifest = parse(raw)
    require(manifest['format'] == FORMAT and manifest['codec'] == CODEC
            and manifest['source_schema'] == 9 and manifest['legacy_revision'] == LEGACY_REVISION
            and manifest['max_row_bytes'] == MAX_ROW)
    for field in ('source_sha256', 'exporter_sha256', 'content_sha256'):
        require(isinstance(manifest[field], str) and re.fullmatch('[0-9a-f]{64}', manifest[field]))
    tables = {}
    require(isinstance(manifest['tables'], list) and 0 < len(manifest['tables']) <= 1024)
    hosts = manifest['host_migrations']
    require(isinstance(hosts, dict) and len(hosts) <= 1024)
    for name, migration in hosts.items():
        require(isinstance(migration, str) and 0 < len(migration.encode()) <= 256
                and not name.startswith('loom_') and name != 'schema')
    for table in manifest['tables']:
        name = table['name']
        require(isinstance(name, str) and name not in tables)
        integer(table['row_count'])
        tagged(table['definition'])
        require(isinstance(table['record_name'], str) and isinstance(table['attributes'], list)
                and all(isinstance(a, str) for a in table['attributes']))
        if name in LAYOUTS:
            require((table['record_name'], table['attributes'], table['type']) == LAYOUTS[name])
            require(table['classification'] == 'loom')
        elif name == 'schema':
            require(table['classification'] == 'schema' and table['row_count'] == 0)
        elif name in hosts:
            require(table['classification'] == 'host')
        else:
            require(table['classification'] == 'unsupported' and table['row_count'] == 0)
        require(table['type'] in ('set', 'ordered_set'))
        tables[name] = table
    require(set(LAYOUTS) - {'loom_import_receipts'} <= tables.keys())
    require(hosts.keys() <= tables.keys())
    instances = manifest['instances']
    require(isinstance(instances, list) and 0 < len(instances) <= 4096)
    declared = {}
    for instance in instances:
        key = identity(['b', instance['id']])
        require(key not in declared and instance['schema_version'] == 9)
        integer(instance['counter'])
        integer(instance['allocated_floor'])
        declared[key] = instance
    chunks = manifest['chunks']
    require(isinstance(chunks, list) and len(chunks) <= 100000)
    counts = dict.fromkeys(tables, 0)
    schemas, counters, floors, readiness = {}, {}, {}, {}
    logical_counts, scopes = {}, set()
    content = hashlib.sha256()
    total = 0
    names = {'manifest.json', 'manifest.sha256'}
    # Duplicate primary keys are tracked on disk, not in memory proportional to history.
    with tempfile.TemporaryDirectory(prefix='loom-export-verify-') as scratch:
        with sqlite3.connect(str(Path(scratch) / 'keys.sqlite')) as db:
            db.execute('CREATE TABLE keys (table_name TEXT, key BLOB, PRIMARY KEY(table_name,key)) WITHOUT ROWID')
            for index, chunk in enumerate(chunks):
                name = f'chunk-{index:06d}.jsonl'
                require(chunk['name'] == name and name not in names)
                names.add(name)
                size = regular(directory / name, MAX_ROW)
                require(size == integer(chunk['bytes'], 1, MAX_ROW))
                integer(chunk['rows'], 1, 128)
                h = hashlib.sha256()
                row_count = 0
                with (directory / name).open('rb') as stream:
                    while line := stream.readline(MAX_ROW + 1):
                        require(len(line) <= MAX_ROW and line.endswith(b'\n'))
                        h.update(line)
                        content.update(line)
                        envelope = parse(line)
                        require(isinstance(envelope, list) and len(envelope) == 2 and envelope[0] == CODEC)
                        tagged(envelope[1])
                        row = value(envelope[1], 't')
                        require(len(row) >= 2)
                        table_name = value(row[0], 'a')
                        table = tables[table_name]
                        require(len(row) == len(table['attributes']) + 1 and table['classification'] != 'unsupported')
                        db.execute('INSERT INTO keys VALUES (?,?)', (table_name, canonical(key_signature(row[1], table['type'] == 'ordered_set'))))
                        inventory(table_name, row, schemas, counters, floors, readiness, logical_counts, scopes)
                        counts[table_name] += 1
                        total += 1
                        row_count += 1
                        require(row_count <= 128)
                require(row_count == chunk['rows'] and h.hexdigest() == chunk['sha256'])
            require(set(p.name for p in directory.iterdir()) == names)
    require(content.hexdigest() == manifest['content_sha256'] and total == manifest['row_count'])
    require(all(counts[name] == table['row_count'] for name, table in tables.items()))
    expected_counts = {}
    require(isinstance(manifest['logical_counts'], list) and len(manifest['logical_counts']) <= 49152)
    for entry in manifest['logical_counts']:
        key = (identity(['b', entry['instance']]), entry['table'])
        require(key not in expected_counts)
        expected_counts[key] = integer(entry['rows'], 1)
    require(expected_counts == logical_counts)
    expected_scopes = set()
    require(isinstance(manifest['scopes'], list) and len(manifest['scopes']) <= 8192)
    for scope in manifest['scopes']:
        tagged(scope['value'])
        key = (identity(['b', scope['instance']]), canonical(key_signature(scope['value'])))
        require(key not in expected_scopes)
        expected_scopes.add(key)
    require(expected_scopes == scopes)
    require(schemas.keys() == declared.keys())
    require(counters.keys() <= schemas.keys() and floors.keys() <= schemas.keys())
    require(all(key in schemas for key, _ in readiness))
    for key, instance in declared.items():
        require(instance['counter'] == counters.get(key, 0) >= floors.get(key, 0)
                and instance['allocated_floor'] == floors.get(key, 0))
        for table, version in [('loom_workflow_index', 2), ('loom_execution_index', 3), ('loom_finish_index', 4)]:
            require(readiness.get((key, table)) == version)
    return {'result': 'passed', 'manifest_sha256': digest, 'source_sha256': manifest['source_sha256'],
            'tables': len(tables), 'instances': len(instances), 'rows': total, 'chunks': len(chunks),
            'host_migrations_required': len(hosts), 'activation_ready': False}


def inventory(name, row, schemas, counters, floors, readiness, logical_counts, scopes):
    if name == 'loom_scoped_schemas':
        key = identity(row[1])
        require(row[2] == ['i', 9] and key not in schemas)
        schemas[key] = 9
    elif name == 'loom_scoped_counters':
        key = identity(row[1])
        require(key not in counters)
        counters[key] = integer(value(row[2], 'i'))
    elif name == 'loom_scoped_records':
        key = value(row[1], 't')
        require(len(key) == 3)
        instance, table, record_id = key
        i = identity(instance)
        table = value(table, 'a')
        require(value(row[2], 't') == key[:2])
        record = value(row[3], 't')
        tag, size = LOGICAL[table]
        require(len(record) == size and record[0] == ['a', tag] and record[1] == record_id)
        logical_counts[i, table] = logical_counts.get((i, table), 0) + 1
        if table == 'projects':
            scope = record[5]
            for field in ('workflow', 'context', 'scope'):
                scope = next(pair[1][1] for pair in value(scope, 'm') if pair[1][0] == ['a', field])
            scopes.add((i, canonical(key_signature(scope))))
            require(len(scopes) <= 8192)
        floor = 0
        if table == 'events':
            floor = integer(value(record_id, 'i'), 1)
        elif table == 'executions':
            raw = base64.b64decode(value(record_id, 'b'), validate=True)
            if raw.startswith(b'execution-'):
                floor = integer(int(raw[len(b'execution-'):]))
        floors[i] = max(floor, floors.get(i, 0))
    elif name in ('loom_workflow_index', 'loom_execution_index', 'loom_finish_index'):
        key = value(row[1], 't')
        if len(key) == 2 and key[1] == ['a', 'ready']:
            identity_key = (identity(key[0]), name)
            require(identity_key not in readiness)
            readiness[identity_key] = value(row[2], 'i')
    require(max(len(schemas), len(counters), len(floors)) <= 4096 and len(readiness) <= 12288)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('bundle', type=Path)
    parser.add_argument('--expected-sha256', required=True, help='Manifest hash retained separately at export')
    args = parser.parse_args()
    try:
        print(json.dumps(verify(args.bundle, args.expected_sha256), sort_keys=True))
    except (ValueError, KeyError, TypeError, IndexError, OSError, sqlite3.Error, RecursionError, StopIteration):
        parser.exit(1, 'Bundle rejected; no data was imported or activated.\n')


if __name__ == '__main__':
    main()
