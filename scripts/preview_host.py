#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Configure or run the PostgreSQL preview host (foreground, no schema changes)."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import secrets
import sys

from preview_postgres import DEFAULT_STATE, HOST, configuration, inspect, read_private, write_private


def configure(state, database):
    manifest = state / 'runtime.json'
    keyfile = state / 'receipt.key'
    if manifest.exists():
        runtime_configuration(state, database)
        return
    # Only explicit setup creates authority. Normal startup never creates a key.
    if not keyfile.exists():
        write_private(keyfile, secrets.token_hex(32) + '\n')
    key = receipt_key(state)
    write_private(manifest, json.dumps(dict(format=1, database_identity=database['identity'],
        receipt_key_sha256=hashlib.sha256(key).hexdigest()), indent=2) + '\n')


def receipt_key(state):
    value = read_private(state / 'receipt.key').strip()
    if len(value) != 64 or any(c not in '0123456789abcdef' for c in value):
        raise RuntimeError('Invalid preview approval key')
    return bytes.fromhex(value)


def runtime_configuration(state, database):
    config = json.loads(read_private(state / 'runtime.json'))
    if (config['format'] != 1 or config['database_identity'] != database['identity']
            or config['receipt_key_sha256'] != hashlib.sha256(receipt_key(state)).hexdigest()):
        raise RuntimeError('Preview runtime identity or approval key mismatch')
    return config


def runtime_environment(state, database, port):
    runtime_configuration(state, database)
    env = {k: v for k, v in os.environ.items() if not k.startswith(('LOOM_', 'RELEASE_', 'PG'))
           and k not in {'MIX_ENV', 'MIX_BUILD_PATH', 'MIX_DEPS_PATH', 'MIX_EXS', 'ERL_LIBS',
                        'ERL_FLAGS', 'ELIXIR_ERL_OPTIONS', 'PHX_SERVER', 'PORT'}}
    # Exercise the normal PostgreSQL default. Supply no migration password, raw
    # runtime password or approval key in environment/configuration provider output.
    env.update(LOOM_PG_HOST=database['host'], LOOM_PG_PORT=str(database['port']),
               LOOM_PG_DATABASE=database['database'], LOOM_PG_USERNAME=database['runtime_role'],
               LOOM_PG_TLS='local', LOOM_PG_PASSWORD_FILE=str(state / 'runtime.password'),
               LOOM_RECEIPT_KEY_FILE=str(state / 'receipt.key'), LOOM_DEMO_SEED='false',
               MIX_ENV='dev', PHX_SERVER='true', PORT=str(port), ERL_FLAGS='+S 4:4')
    return env


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=('configure', 'run'))
    parser.add_argument('--state', type=Path, default=DEFAULT_STATE)
    parser.add_argument('--port', type=int, default=4116, help='Host loopback port (default: 4116)')
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        raise RuntimeError('Invalid host port')
    os.umask(0o077)
    state = args.state.resolve()
    if state.stat().st_mode & 0o077 or state.stat().st_uid != os.getuid():
        raise RuntimeError('State directory must be owned by this user with mode 0700')
    with (state / '.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        database = configuration(state)
        if args.command == 'configure':
            configure(state, database)
            print('Preview runtime configured; approval key retained in private storage')
            return
        env = runtime_environment(state, database, args.port)
        container = inspect(database)
        if not container or not container['running']:
            raise RuntimeError('Preview database is not running')
    os.chdir(HOST)
    os.execvpe('mix', ['mix', 'run', '--no-halt'], env)


if __name__ == '__main__':
    try:
        main()
    except (RuntimeError, OSError, ValueError, KeyError) as error:
        print(f'Preview host: {error}', file=sys.stderr)
        sys.exit(1)
