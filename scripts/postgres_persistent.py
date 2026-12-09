# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Owned SSD-backed PostgreSQL fixtures shared by PG-6 operating/load gates."""
import json
import os
from pathlib import Path
import secrets
import signal
import socket
import subprocess
import tempfile
import time

from check_d3_release import ROOT, HOST, source_digest, stop
from check_postgres_foundation import IMAGE


class PersistentPostgres:
    def __init__(self, output, phase):
        self.output = Path(output).resolve()
        self.output.mkdir(parents=True, exist_ok=False)
        # Reuse the release environment's explicit isolation without creating another report.
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(('LOOM_', 'RELEASE_'))
                    and k not in {'MIX_ENV', 'MIX_BUILD_PATH', 'MIX_DEPS_PATH', 'MIX_EXS', 'ERL_LIBS', 'ERL_FLAGS', 'ELIXIR_ERL_OPTIONS', 'PHX_SERVER', 'PORT', 'DEBUG'}}
        self.admin, self.runtime = secrets.token_hex(24), secrets.token_hex(24)
        self.project = 'loom-pg6-' + secrets.token_hex(6)
        self.disk = Path(tempfile.mkdtemp(prefix=self.project+'-', dir=ROOT/'_build'))
        receipt_key = self.disk / 'receipt.key'
        receipt_key.write_text(secrets.token_hex(32) + '\n')
        receipt_key.chmod(0o600)
        self.env['LOOM_RECEIPT_KEY_FILE'] = str(receipt_key)
        self.created = []
        self.report = dict(phase=phase, result='running', source_sha256=source_digest(),
            revision=subprocess.check_output(['git','rev-parse','HEAD'],cwd=ROOT,text=True).strip(),
            image=IMAGE, steps=[], scenarios=[], media=str(self.disk))
        self.env.update(LOOM_PG6_FIXTURE='1', LOOM_STORAGE='postgres', LOOM_PG_HOST='127.0.0.1',
            LOOM_PG_USERNAME='loom_runtime', LOOM_PG_PASSWORD=self.runtime, LOOM_PG_ADMIN_PASSWORD=self.admin,
            LOOM_PG_TLS='local', LOOM_PG_DATABASE='loom_pg6_fixture', MIX_ENV='dev', PHX_SERVER='false',
            ERL_FLAGS='+S 4:4', LOOM_PG6_OUTPUT=str(self.output))
        self.write()

    def write(self):
        (self.output/'report.json').write_text(json.dumps(self.report,indent=2)+'\n')

    def safe(self, value):
        return value.replace(self.admin,'[REDACTED]').replace(self.runtime,'[REDACTED]')

    def run(self, name, args, *, cwd=ROOT, timeout=180, env=None, input=None, check=True, expected=0):
        print('START', name, flush=True)
        step=dict(name=name, result='running', log=name+'.log')
        self.report['steps'].append(step); self.write()
        started=time.monotonic()
        try:
            p=subprocess.run(args,cwd=cwd,env=self.env | (env or {}),input=input,
                stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=timeout)
            output=self.safe(p.stdout)
            (self.output/step['log']).write_text(output)
            step.update(result='passed' if p.returncode==expected else 'failed',exit_code=p.returncode,
                        seconds=round(time.monotonic()-started,3))
            self.write()
            if check and p.returncode!=expected: raise RuntimeError(name+' failed; see '+str(self.output/step['log']))
            print(step['result'].upper(),name,flush=True)
            return p
        except BaseException as e:
            if isinstance(e,subprocess.TimeoutExpired):
                output=e.stdout or ''
                if isinstance(output,bytes): output=output.decode(errors='replace')
                (self.output/step['log']).write_text(self.safe(output))
            step.update(result='failed',seconds=round(time.monotonic()-started,3))
            self.write(); raise

    def start(self, name='primary', data=None, max_connections=16):
        assert isinstance(max_connections, int) and 16 <= max_connections <= 128
        self.connection_limit = max_connections
        with socket.socket() as s:
            s.bind(('127.0.0.1',0)); port=s.getsockname()[1]
        data=Path(data or self.disk/name); data.mkdir(exist_ok=True)
        archive=self.disk/'archive'; archive.mkdir(exist_ok=True)
        backups=self.disk/'backups'; backups.mkdir(exist_ok=True)
        private=self.disk/(name+'.env')
        private.write_text('POSTGRES_USER=loom_migrator\nPOSTGRES_DB=loom_pg6_fixture\nPOSTGRES_PASSWORD='+self.admin+
                           '\nLOOM_PG_RUNTIME_PASSWORD='+self.runtime+'\nPGDATA=/var/lib/postgresql/data\n')
        private.chmod(0o600)
        container=self.project+'-'+name
        self.created.append(container)
        command=['docker','run','-d','--name',container,'--memory','2g','--memory-swap','2g',
            '-p',f'127.0.0.1:{port}:5432','--env-file',str(private),
            '-v',str(data)+':/var/lib/postgresql/data','-v',str(archive)+':/archive','-v',str(backups)+':/backups',
            '-v',str(ROOT/'examples/postgres/init.sh')+':/docker-entrypoint-initdb.d/10-loom.sh:ro',
            IMAGE,'postgres','-c','shared_buffers=256MB','-c','work_mem=8MB','-c',f'max_connections={max_connections}',
            '-c','fsync=on','-c','synchronous_commit=on','-c','full_page_writes=on',
            '-c','wal_level=replica','-c','archive_mode='+('on' if name=='primary' else 'off'),'-c',"archive_command=(test ! -f /archive/%f && cp %p /archive/%f && sync -f /archive/%f) || cmp -s %p /archive/%f"]
        self.run('start-'+name,command)
        self.run('archive-permissions-'+name,['docker','exec','-u','root',container,'chown','postgres:postgres','/archive','/backups'])
        deadline=time.monotonic()+60
        while True:
            p=subprocess.run(['docker','exec',container,'pg_isready','-h','127.0.0.1','-U','loom_migrator','-d','loom_pg6_fixture'],capture_output=True)
            if p.returncode==0: break
            if time.monotonic()>deadline:
                self.run('failed-start-'+name,['docker','logs',container]); raise RuntimeError('Database startup timeout')
            time.sleep(.2)
        self.env['LOOM_PG_PORT']=str(port)
        self.container=container
        return container,port

    def sql(self, name, sql, *, container=None, database='loom_pg6_fixture'):
        return self.run(name,['docker','exec','-i',container or self.container,'psql','-X','-qAt',
            '-v','ON_ERROR_STOP=1','-U','loom_migrator','-d',database],input=sql).stdout.strip()

    def fixture(self, name, script, *args, env=None, timeout=180):
        return self.run(name,['mix','run','--no-start',str(ROOT/'scripts'/script),*args],cwd=HOST,env=env,timeout=timeout)

    def inventory(self):
        for name,command in [('filesystem',['findmnt','-T',str(self.disk),'-J','-o','TARGET,SOURCE,FSTYPE,OPTIONS']),
                             ('disk',['lsblk','-J','-d','-o','NAME,ROTA,TYPE,SIZE']),('cpu',['lscpu','-J']),
                             ('memory',['free','-b']),('space',['df','-B1',str(self.disk)]),('load',['uptime'])]:
            self.run(name,command)
        fs=json.loads((self.output/'filesystem.log').read_text())['filesystems'][0]
        if fs['fstype'] in ('tmpfs','ramfs','overlay'): raise RuntimeError('Persistent disk fixture required')
        settings=json.loads(self.sql('database-settings',"SELECT json_object_agg(name,setting) FROM pg_settings WHERE name IN ('fsync','synchronous_commit','full_page_writes','shared_buffers','work_mem','max_connections','archive_mode','wal_level','server_version');"))
        assert all(settings[k]=='on' for k in ('fsync','synchronous_commit','full_page_writes','archive_mode'))
        assert settings['shared_buffers']=='32768' and settings['work_mem']=='8192' and settings['max_connections']==str(self.connection_limit)
        self.run('container-limits',['docker','inspect','--format',
            '{{json .HostConfig.Memory}} {{json .HostConfig.MemorySwap}} {{json .HostConfig.NanoCpus}} {{json .HostConfig.CpusetCpus}}',self.container])
        self.report['settings']=settings; self.report['filesystem']=fs; self.write()

    def scenario(self, name, **values):
        self.report['scenarios'].append(dict(name=name,result='passed',**values)); self.write()

    def finish(self):
        assert source_digest()==self.report['source_sha256'],'Source changed during qualification'
        self.report['result']='passed'; self.write()

    def cleanup(self):
        try:
            if self.created: self.run('cleanup',['docker','rm','-f',*self.created])
            # Remove only the uniquely-owned scratch tree, through a container for postgres-owned files.
            self.run('disk-cleanup',['docker','run','--rm','-v',str(self.disk)+':/owned',IMAGE,'sh','-c','rm -rf /owned/*'])
            self.disk.rmdir()
        except BaseException:
            self.report['result']='failed'; raise
        finally: self.write()


def interrupted(signum, frame):
    raise KeyboardInterrupt('Qualification interrupted by signal '+str(signum))
