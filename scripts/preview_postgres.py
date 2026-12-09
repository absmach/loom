#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Manage the dashboard preview's owned, persistent PostgreSQL database."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import secrets
import socket
import stat
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / 'examples/dashboard_host'
DEFAULT_STATE = HOST / 'data/postgres-preview'
IMAGE = 'postgres:18.6@sha256:86c951e05bf56c93d95d397747fb8820ac76cc3bedb78f43abd83eedbe3666ae'
LABEL = 'org.absmach.loom.preview-database'


def run(args, **kwargs):
    result = subprocess.run(args, capture_output=True, text=True, timeout=180, **kwargs)
    if result.returncode:
        # Subprocess diagnostics can include connection configuration. Never echo them.
        raise RuntimeError(f'{Path(args[0]).name} failed (exit {result.returncode})')
    return result.stdout.strip()


def write_private(path, value):
    with open(path, 'x', opener=lambda p, flags: os.open(p, flags, 0o600)) as stream:
        stream.write(value)


def read_private(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_mode & 0o077 or info.st_uid != os.getuid():
        raise RuntimeError(f'Expected an owner-only regular file: {path.name}')
    return path.read_text()


def filesystem(state):
    info = json.loads(run(['findmnt', '-T', str(state), '-J', '-o', 'TARGET,SOURCE,FSTYPE']))['filesystems'][0]
    if info['fstype'] in ('tmpfs', 'ramfs', 'overlay'):
        raise RuntimeError('A persistent disk filesystem is required')
    return info


def initialize(state, port):
    if (state / 'manifest.json').exists():
        raise RuntimeError('Already initialized; use start or status')
    if any(p.name != '.lock' for p in state.iterdir()):
        raise RuntimeError('Initialization requires an empty state directory')
    media = filesystem(state)
    with socket.socket() as listener:
        listener.bind(('127.0.0.1', port))
        port = listener.getsockname()[1]
    identity = 'loom-preview-' + secrets.token_hex(8)
    admin, runtime = secrets.token_hex(32), secrets.token_hex(32)
    (state / 'postgres').mkdir(mode=0o700)
    write_private(state / 'admin.password', admin + '\n')
    write_private(state / 'runtime.password', runtime + '\n')
    write_private(state / 'container.env',
                  'POSTGRES_USER=loom_migrator\nPOSTGRES_DB=loom_preview\n'
                  f'POSTGRES_PASSWORD={admin}\nLOOM_PG_RUNTIME_PASSWORD={runtime}\n'
                  'PGDATA=/var/lib/postgresql/data\n')
    manifest = dict(format=1, identity=identity, container=identity, image=IMAGE,
                    host='127.0.0.1', port=port, database='loom_preview',
                    admin_role='loom_migrator', runtime_role='loom_runtime',
                    state=str(state), data=str(state / 'postgres'), filesystem=media)
    write_private(state / 'manifest.json', json.dumps(manifest, indent=2) + '\n')


def configuration(state):
    config = json.loads(read_private(state / 'manifest.json'))
    if (config['format'] != 1 or config['image'] != IMAGE or config['state'] != str(state)
            or config['data'] != str(state / 'postgres') or config['host'] != '127.0.0.1'
            or config['database'] != 'loom_preview' or config['admin_role'] != 'loom_migrator'
            or config['runtime_role'] != 'loom_runtime'
            or config['container'] != config['identity']):
        raise RuntimeError('Unexpected preview database configuration')
    for name in ('admin.password', 'runtime.password'):
        value = read_private(state / name).strip()
        if len(value) != 64 or any(c not in '0123456789abcdef' for c in value):
            raise RuntimeError('Invalid preview credential file')
    expected_env = ('POSTGRES_USER=loom_migrator\nPOSTGRES_DB=loom_preview\n'
                    + 'POSTGRES_PASSWORD=' + read_private(state / 'admin.password').strip() + '\n'
                    + 'LOOM_PG_RUNTIME_PASSWORD=' + read_private(state / 'runtime.password').strip() + '\n'
                    + 'PGDATA=/var/lib/postgresql/data\n')
    if read_private(state / 'container.env') != expected_env:
        raise RuntimeError('Container credential file does not match the configured credentials')
    if (state / 'postgres').is_symlink() or not (state / 'postgres').is_dir():
        raise RuntimeError('Owned database directory is missing or is a symlink')
    return config


def inspect(config):
    names = run(['docker', 'container', 'ls', '-a', '--format', '{{.Names}}']).splitlines()
    if config['container'] not in names:
        return None
    # Select only non-secret fields; never retrieve Docker's environment.
    value = json.loads(run(['docker', 'inspect', '--format',
        '{"labels":{{json .Config.Labels}},"image":{{json .Config.Image}},'
        '"mounts":{{json .Mounts}},"ports":{{json .HostConfig.PortBindings}},'
        '"running":{{json .State.Running}},"id":{{json .Id}}}', config['container']]))
    data = [m for m in value['mounts'] if m['Destination'] == '/var/lib/postgresql/data']
    if ((value['labels'] or {}).get(LABEL) != config['identity'] or value['image'] != IMAGE
            or len(data) != 1 or data[0]['Source'] != config['data'] or data[0]['Type'] != 'bind'
            or value['ports'] != {'5432/tcp': [{'HostIp': '127.0.0.1', 'HostPort': str(config['port'])}]}):
        raise RuntimeError('Container ownership or configuration mismatch; refusing operation')
    return value


def start(state, config):
    filesystem(state)
    container = inspect(config)
    if container is None:
        run(['docker', 'run', '-d', '--name', config['container'], '--label', LABEL + '=' + config['identity'],
             '--restart', 'unless-stopped', '--memory', '2g', '--memory-swap', '2g',
             '-p', f"127.0.0.1:{config['port']}:5432", '--env-file', str(state / 'container.env'),
             '-v', config['data'] + ':/var/lib/postgresql/data',
             '-v', str(ROOT / 'examples/postgres/init.sh') + ':/docker-entrypoint-initdb.d/10-loom.sh:ro',
             IMAGE, 'postgres', '-c', 'shared_buffers=256MB', '-c', 'work_mem=8MB',
             '-c', 'max_connections=16', '-c', 'fsync=on', '-c', 'synchronous_commit=on',
             '-c', 'full_page_writes=on'])
    elif not container['running']:
        run(['docker', 'start', config['container']])
    deadline = time.monotonic() + 60
    while True:
        ready = subprocess.run(['docker', 'exec', config['container'], 'pg_isready', '-h', '127.0.0.1',
                                '-U', config['admin_role'], '-d', config['database']], capture_output=True, timeout=10)
        if ready.returncode == 0:
            return
        if time.monotonic() >= deadline:
            raise RuntimeError('PostgreSQL readiness timeout; data retained')
        time.sleep(0.5)


def prepare(state, config):
    container = inspect(config)
    if not container or not container['running']:
        raise RuntimeError('Start the database before preparing its schema')
    env = {k: v for k, v in os.environ.items() if not k.startswith(('LOOM_', 'RELEASE_'))
           and k not in {'MIX_ENV', 'MIX_BUILD_PATH', 'MIX_DEPS_PATH', 'MIX_EXS', 'ERL_LIBS',
                        'ERL_FLAGS', 'ELIXIR_ERL_OPTIONS', 'PHX_SERVER', 'PORT'}}
    env.update(LOOM_STORAGE='postgres', LOOM_PG_HOST=config['host'], LOOM_PG_PORT=str(config['port']),
               LOOM_PG_DATABASE=config['database'], LOOM_PG_USERNAME=config['runtime_role'],
               LOOM_PG_TLS='local', LOOM_PG_PREVIEW_STATE=str(state), MIX_ENV='dev',
               PHX_SERVER='false', ERL_FLAGS='+S 4:4')
    output = run(['mix', 'run', '--no-start', 'scripts/prepare_preview_database.exs'], cwd=HOST, env=env)
    if 'PREVIEW_SCHEMA_READY core=9 host=2 runtime=verified' not in output:
        raise RuntimeError('Schema readiness verification did not complete')
    print('PREVIEW_SCHEMA_READY core=9 host=2 runtime=verified')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=('init', 'start', 'prepare', 'status', 'stop'))
    parser.add_argument('--state', type=Path, default=DEFAULT_STATE)
    parser.add_argument('--port', type=int, default=0, help='Init only: loopback port (0 selects a free port)')
    args = parser.parse_args()
    os.umask(0o077)
    state = args.state.resolve()
    if args.command == 'init':
        state.mkdir(parents=True, mode=0o700, exist_ok=True)
    if state.stat().st_mode & 0o077 or state.stat().st_uid != os.getuid():
        raise RuntimeError('State directory must be owned by this user with mode 0700')
    with (state / '.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if args.command == 'init':
            initialize(state, args.port)
        config = configuration(state)
        if args.command == 'start':
            start(state, config)
        elif args.command == 'prepare':
            prepare(state, config)
        elif args.command == 'stop':
            container = inspect(config)
            if container and container['running']:
                run(['docker', 'stop', '--time', '30', config['container']])
        container = inspect(config)
        print(json.dumps(config | {'running': bool(container and container['running']),
                                   'container_id': container['id'] if container else None}, indent=2))


if __name__ == '__main__':
    try:
        main()
    except (RuntimeError, OSError, ValueError, KeyError, subprocess.TimeoutExpired) as error:
        # Timeout errors may contain arguments; none of this launcher's commands contain secrets.
        print(f'Preview database: {error}', file=sys.stderr)
        sys.exit(1)
