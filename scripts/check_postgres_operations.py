#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""PG-6.2/3: SSD-backed backup/PITR and operating-failure qualification."""
import argparse
import hashlib
import json
from pathlib import Path
import signal
import subprocess
import time

from postgres_persistent import PersistentPostgres, ROOT, HOST, IMAGE, interrupted, stop


def backup(q):
    primary,port=q.container,q.env['LOOM_PG_PORT']
    q.sql('before-backup',"INSERT INTO public.pg6_markers VALUES('before');")
    q.fixture('backup-seed','pg6_backup.exs','seed')
    q.run('logical-backup',['docker','exec',primary,'pg_dump','-U','loom_migrator','-d','loom_pg6_fixture','-Fc','-f','/backups/logical.dump'])
    q.run('logical-artifact',['docker','cp',primary+':/backups/logical.dump',str(q.output/'logical.dump')])
    (q.output/'logical.dump').chmod(0o600)
    q.report['logical_sha256']=hashlib.sha256((q.output/'logical.dump').read_bytes()).hexdigest(); q.write()
    q.run('physical-backup',['docker','exec','-u','postgres',primary,'pg_basebackup','-U','loom_migrator','-D','/backups/base',
        '--checkpoint=fast','--wal-method=stream','--manifest-checksums=SHA256'],timeout=300)
    q.run('verify-backup',['docker','exec','-u','postgres',primary,'pg_verifybackup','/backups/base'])
    q.run('backup-manifest',['docker','cp',primary+':/backups/base/backup_manifest',str(q.output/'backup_manifest.json')])
    q.run('corrupt-backup',['docker','exec','-u','postgres',primary,'sh','-c',
        'cp /backups/base/PG_VERSION /backups/version.saved && printf broken > /backups/base/PG_VERSION'])
    rejected=q.run('reject-corrupt-backup',['docker','exec','-u','postgres',primary,'pg_verifybackup','/backups/base'],expected=1)
    assert rejected.returncode!=0,'Corrupted backup accepted'
    q.run('restore-backup-file',['docker','exec','-u','postgres',primary,'mv','/backups/version.saved','/backups/base/PG_VERSION'])
    q.run('verify-repaired-artifact',['docker','exec','-u','postgres',primary,'pg_verifybackup','/backups/base'])
    q.scenario('physical_manifest_rejects_corruption')
    q.sql('recovery-boundary',"INSERT INTO public.pg6_markers VALUES('boundary'); SELECT pg_create_restore_point('pg6_boundary');")
    q.fixture('after-boundary-host-write','pg6_backup.exs','late')
    segment=q.sql('late-write-and-switch',"INSERT INTO public.pg6_markers VALUES('after'); SELECT pg_walfile_name(pg_current_wal_lsn()); SELECT pg_switch_wal();").splitlines()[0]
    deadline=time.monotonic()+60
    while not (q.disk/'archive'/segment).exists():
        if time.monotonic()>deadline: raise RuntimeError('WAL archive did not reach post-boundary write')
        time.sleep(.2)
    q.scenario('archive_contains_post_target_wal',segment=segment)
    # Fresh initialized cluster: both roles exist independently before restoring grants/ownership.
    started=time.monotonic()
    logical,_=q.start('logical')
    q.run('logical-restore',['docker','exec',logical,'pg_restore','-U','loom_migrator','-d','loom_pg6_fixture',
        '--exit-on-error','/backups/logical.dump'])
    q.fixture('logical-verify','pg6_backup.exs','verify')
    assert q.sql('logical-boundary',"SELECT string_agg(id,',' ORDER BY id) FROM public.pg6_markers;")=='before'
    q.fixture('logical-second-reopen','pg6_backup.exs','verify')
    q.scenario('logical_restore_and_two_host_reopens',seconds=round(time.monotonic()-started,3))
    q.run('stop-logical',['docker','stop',logical])
    for name,pitr in [('physical',False),('pitr',True)]:
        started=time.monotonic()
        command='cp -a /owned/backups/base /owned/'+name
        if pitr:
            command += "; printf \"restore_command = 'cp /archive/%%f %%p'\\nrecovery_target_name = 'pg6_boundary'\\nrecovery_target_action = 'promote'\\n\" >> /owned/pitr/postgresql.auto.conf; touch /owned/pitr/recovery.signal; chown -R postgres:postgres /owned/pitr"
        q.run('copy-'+name,['docker','run','--rm','-v',str(q.disk)+':/owned',IMAGE,'sh','-c',command])
        restored,_=q.start(name,data=q.disk/name)
        expected='before,boundary' if pitr else 'before'
        assert q.sql(name+'-boundary',"SELECT string_agg(id,',' ORDER BY id) FROM public.pg6_markers;")==expected
        assert q.sql(name+'-writable','SELECT NOT pg_is_in_recovery();')=='t'
        q.fixture(name+'-verify','pg6_backup.exs','verify')
        q.fixture(name+'-second-reopen','pg6_backup.exs','verify')
        q.scenario(name+'_restore_and_two_host_reopens',seconds=round(time.monotonic()-started,3),boundary=expected)
        q.run('stop-'+name,['docker','stop',restored])
    q.container=primary; q.env['LOOM_PG_PORT']=port


def failures(q):
    # SQL transaction/ownership/fault tests use this same persistent primary.
    q.env.update(LOOM_PG_TEST_PORT=q.env['LOOM_PG_PORT'],LOOM_PG_TEST_MIGRATOR_PASSWORD=q.admin,
                 LOOM_PG_TEST_RUNTIME_PASSWORD=q.runtime,LOOM_PG_ENGINE_TEST='1')
    for db in ('loom_pg2','loom_pg3'):
        q.sql('create-'+db,'CREATE DATABASE '+db+';')
    from postgres_commit_proxy import CommitProxy, EngineProxy
    with CommitProxy(int(q.env['LOOM_PG_PORT'])) as proxy:
        q.env['LOOM_PG_COMMIT_PROXY_PORT']=str(proxy.server_address[1])
        try:
            q.run('persistent-store-failures',['rebar3','eunit','--module=loom_store_accounting_tests,loom_pg_pending_tests,loom_pg_store_tests'],timeout=300)
            assert proxy.lost_commit_replies==1
            q.scenario('deadlocks_serialization_fencing_and_lost_commit',lost_commit_replies=proxy.lost_commit_replies)
        finally: proxy.shutdown()
    with EngineProxy(int(q.env['LOOM_PG_PORT'])) as proxy:
        q.env.update(LOOM_PG_ENGINE_PROXY_PORT=str(proxy.server_address[1]),LOOM_PG_ENGINE_CONTROL_PORT=str(proxy.control.server_address[1]))
        try:
            q.run('persistent-engine-failures',['rebar3','eunit','--module=loom_pg_engine_tests'],timeout=300)
            assert proxy.held_commit_replies==3
            q.scenario('engine_uncertainty_owner_loss_and_transport_outage',held_commit_replies=proxy.held_commit_replies)
        finally: proxy.shutdown()
    q.fixture('pool-and-lock-exhaustion','pg6_failures.exs')
    q.scenario('pool_and_server_connection_exhaustion_lock_timeout_and_recovery')
    q.fixture('primary-before-crash','pg6_backup.exs','verify')
    ready=q.output/'host-ready'
    with (q.output/'live-host.log').open('w') as log:
        process=subprocess.Popen(['mix','run','--no-start',str(ROOT/'scripts/pg6_backup.exs'),'live'],
            cwd=HOST,env=q.env,stdout=log,stderr=subprocess.STDOUT,start_new_session=True)
        try:
            deadline=time.monotonic()+30
            while not ready.exists():
                if process.poll() is not None or time.monotonic()>deadline: raise RuntimeError('Live host did not start')
                time.sleep(.1)
            q.run('kill-primary',['docker','kill','--signal=KILL',q.container])
            assert process.wait(timeout=30)==0
            assert 'OWNERSHIP_LOST_HOST_STOPPED' in (q.output/'live-host.log').read_text()
            started=time.monotonic()
            q.run('restart-primary',['docker','start',q.container])
            deadline=time.monotonic()+60
            while subprocess.run(['docker','exec',q.container,'pg_isready','-U','loom_migrator'],capture_output=True).returncode:
                if time.monotonic()>deadline: raise RuntimeError('Primary recovery timeout')
                time.sleep(.2)
            q.fixture('primary-after-crash','pg6_backup.exs','verify')
            q.scenario('sigkill_primary_durable_recovery_and_explicit_host_restart',seconds=round(time.monotonic()-started,3))
        finally: stop(process)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output',type=Path,required=True)
    parser.add_argument('--only',choices=('backup','all'),default='all')
    args=parser.parse_args()
    q=PersistentPostgres(args.output,'PG-6.2/3')
    old=signal.signal(signal.SIGTERM,interrupted)
    try:
        q.start(); q.inventory()
        q.run('dependencies',['mix','deps.get'],cwd=HOST)
        q.run('compile',['mix','compile','--warnings-as-errors'],cwd=HOST)
        q.fixture('migrate','pg6_database.exs','migrate')
        backup(q)
        if args.only=='all':
            # The backup source has an intentional post-boundary workflow. For failure
            # checks use the independently restored logical database, not altered evidence.
            primary=q.container
            q.run('restore-source-for-faults',['docker','exec',primary,'pg_restore','-U','loom_migrator','-d','loom_pg6_fixture',
                '--clean','--if-exists','--exit-on-error','/backups/logical.dump'])
            failures(q)
        q.report['scope']=args.only; q.finish()
    except BaseException as e:
        q.report.update(result='failed',error=q.safe(str(e))); q.write(); raise
    finally:
        q.cleanup(); signal.signal(signal.SIGTERM,old)
    print('PG-6 operating qualification passed:',q.output/'report.json',flush=True)


if __name__=='__main__': main()
