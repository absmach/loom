#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Persistent PostgreSQL dashboard load evidence. --probe never qualifies PG-6."""
import argparse
import json
import signal
import socket
import subprocess
import time
from pathlib import Path

from postgres_persistent import PersistentPostgres, ROOT, HOST, interrupted, stop
from check_dashboard_load import wait_file


def sample(q):
    sql = """SELECT json_build_object('at',extract(epoch from clock_timestamp()),
      'database_bytes',pg_database_size(current_database()),'wal_bytes',(SELECT wal_bytes FROM pg_stat_wal),
      'runtime_connections',(SELECT count(*) FROM pg_stat_activity WHERE usename='loom_runtime'),
      'admin_connections',(SELECT count(*) FROM pg_stat_activity WHERE usename='loom_migrator'),
      'lock_waiters',(SELECT count(*) FROM pg_stat_activity WHERE wait_event_type='Lock'),
      'deadlocks',(SELECT deadlocks FROM pg_stat_database WHERE datname=current_database()));"""
    p = subprocess.run(['docker','exec','-i',q.container,'psql','-XqAt','-v','ON_ERROR_STOP=1',
                        '-U','loom_migrator','-d','loom_pg6_fixture'],input=sql,text=True,capture_output=True,check=True,timeout=10)
    value = json.loads(p.stdout)
    p = subprocess.run(['docker','exec',q.container,'cat','/sys/fs/cgroup/memory.current'],text=True,capture_output=True,check=True,timeout=10)
    value['container_bytes'] = int(p.stdout)
    return value


def load(q, runs, viewers, seconds, baseline=False):
    with socket.socket() as sock:
        sock.bind(('127.0.0.1',0)); port=sock.getsockname()[1]
    env=q.env | dict(PHX_SERVER='true',PORT=str(port),LOOM_BUDGET_MICROUNITS='1000000',LOOM_LOAD_OUTPUT=str(q.output),
        LOOM_LOAD_RUNS=str(runs),LOOM_LOAD_VIEWERS=str(viewers),LOOM_LOAD_SECONDS=str(seconds),
        LOOM_DASHBOARD_URL=f'http://127.0.0.1:{port}')
    samples=[]
    with (q.output/'server.log').open('w') as log:
        server=subprocess.Popen(['mix','run','--no-start',str(ROOT/'scripts'/('check_dashboard_load.exs' if baseline else 'pg6_load.exs'))],cwd=HOST,env=env,
                                stdout=log,stderr=subprocess.STDOUT,start_new_session=True)
        browser=None
        try:
            print('START seed',runs,flush=True)
            wait_file(q.output/'ready.json',server,max(300,runs*2))
            print('START load',seconds,'seconds /',viewers,'viewers',flush=True)
            samples.append(sample(q))
            with (q.output/'browser.log').open('w') as blog:
                browser=subprocess.Popen(['node',str(ROOT/'scripts'/('check_dashboard_load.cjs' if baseline else 'pg6_load.cjs'))],cwd=ROOT,env=env,
                    stdout=blog,stderr=subprocess.STDOUT,start_new_session=True)
                deadline=time.monotonic()+seconds+240
                while browser.poll() is None:
                    if server.poll() is not None or time.monotonic()>deadline:
                        raise RuntimeError('Load host exited or timed out; see server.log')
                    samples.append(sample(q))
                    (q.output/'database-samples.json').write_text(json.dumps(samples,indent=2)+'\n')
                    time.sleep(5)
                if browser.returncode: raise RuntimeError('Browser failed; see browser.log')
                if server.wait(timeout=90): raise RuntimeError('Server failed; see server.log')
                samples.append(sample(q))
                (q.output/'database-samples.json').write_text(json.dumps(samples,indent=2)+'\n')
        finally:
            if browser is not None: stop(browser)
            stop(server)
    server=json.loads((q.output/'server.json').read_text())
    browser=json.loads((q.output/'browser.json').read_text())
    mem=server['memory']['samples']; metrics=server['measurements_ms']
    tier=0 if runs<=1000 else 1 if runs<=10000 else 2
    checks={
      'all_workflows_completed':server['produced']==seconds*4,
      'completion_p95_under_5s':server['producer']['p95']<5000,
      'completion_p99_under_10s':server['producer']['p99']<10000,
      'offered_lag_under_2s':server['offered_lag']['max']<2000,
      'beam_memory_bound':max(x['vm_bytes'] for x in mem)<(1,2,4)[tier]*1024**3,
      'viewer_memory_under_32MiB':max(x['largest_viewer_bytes'] for x in mem)<32*1024**2,
      'viewer_mailbox_under_100':max(x['max_viewer_queue'] for x in mem)<100,
      'viewers_closed':server['memory']['settled']['live_viewers']==0,
      'no_browser_errors':browser['errors']==[],
      'database_memory_under_2GiB':max(x['container_bytes'] for x in samples)<2*1024**3,
      'database_size_bound':max(x['database_bytes'] for x in samples)<(1,2,8)[tier]*1024**3,
      'wal_growth_under_4GiB':samples[-1]['wal_bytes']-samples[0]['wal_bytes']<4*1024**3,
      'checkout_p95_under_100ms':metrics['checkout']['p95']<100,
      'checkout_p99_under_500ms':metrics['checkout']['p99']<500,
      'connections_at_most_9':max(x['runtime_connections'] for x in samples)<=9,
      'admin_connections_at_most_2':max(x['admin_connections'] for x in samples)<=2}
    for kind in ('list','history'):
        for percentile,bound in [('p95',2000),('p99',5000)]:
            checks[f'{kind}_{percentile}_under_{bound}ms']=metrics[kind][percentile]<bound
    if viewers:
        checks.update(search_p95_under_3s=browser['interaction_ms']['p95']<3000,
            render_p95_under_500ms=metrics['render']['p95']<500,
            all_viewers_observed=max(x['live_viewers'] for x in mem)>=viewers,
            patch_gap_under_10s=all((p['patch_gap_ms']['max'] or 0)<10000 for p in browser['pages']))
    q.report.update(checks=checks,profile=dict(runs=runs,viewers=viewers,seconds=seconds),samples=samples)
    q.write()
    if not all(checks.values()): raise RuntimeError('Load gates failed: '+', '.join(k for k,v in checks.items() if not v))


def retained_fingerprint(q, label):
    # Only durable payload tables: ownership epoch/backend PID must change on reopen.
    tables=['workflows','tasks','attempts','events','activity','workflow_commands','task_history','attempt_fields']
    result={}
    for table in tables:
        value=q.sql(label+'-'+table, "SELECT json_build_object('rows',count(*),'sha256',"
            "encode(sha256(convert_to(coalesce(string_agg(h,'' ORDER BY h),''),'UTF8')),'hex')) "
            "FROM (SELECT encode(sha256(payload),'hex') h FROM loom."+table+") records;")
        result[table]=json.loads(value)
    return result


def plans(q):
    # Actual planner choices on this retained cohort; no forced planner switches.
    statements={
      'creation':"SELECT coalesce(query_payload,payload) FROM loom.workflows WHERE instance_id='dashboard-demo'::bytea AND scope=(SELECT scope FROM loom.workflows GROUP BY scope ORDER BY count(*) DESC LIMIT 1) AND created_at_ms>=0 AND created_at_ms<9007199254740991 ORDER BY created_at_ms DESC,workflow_id DESC LIMIT 200001",
      'finish':"SELECT coalesce(query_payload,payload) FROM loom.workflows WHERE instance_id='dashboard-demo'::bytea AND status=ANY(ARRAY['completed','failed','rejected','cancelled']) AND scope=(SELECT scope FROM loom.workflows GROUP BY scope ORDER BY count(*) DESC LIMIT 1) AND (finished_at_ms>=0 OR finished_at_ms IS NULL) ORDER BY status COLLATE \"C\",finished_at_ms ASC NULLS LAST,workflow_id LIMIT 200001",
      'attempts':"SELECT coalesce(query_payload,payload) FROM loom.attempts WHERE instance_id='dashboard-demo'::bytea AND workflow_id=ANY(ARRAY(SELECT workflow_id FROM loom.workflows WHERE instance_id='dashboard-demo'::bytea)) ORDER BY workflow_id,attempt_id LIMIT 200001"
    }
    for name,statement in statements.items():
        q.sql('plan-'+name,'EXPLAIN (ANALYZE,BUFFERS,FORMAT JSON) '+statement+';')


def restart_and_restore(q, runs, seconds, baseline=False):
    before=retained_fingerprint(q,'retained-before')
    plans(q)
    if not baseline:
        q.fixture('retained-records','pg6_reconcile.exs',env=dict(
            LOOM_LOAD_RECORDS=str(runs+runs//10+seconds*4),
            LOOM_LOAD_RECORD_REPORT=str(q.output/'retained-records.json')),timeout=1800)
    expected=runs+2+seconds*4
    env=dict(LOOM_LOAD_EXPECTED=str(expected),LOOM_LOAD_RESTART_REPORT=str(q.output/'restart.json'))
    q.fixture('restart-readiness','pg6_load_restart.exs',env=env,timeout=180)
    result=json.loads((q.output/'restart.json').read_text())
    bound=15000 if runs<=1000 else 30000 if runs<=10000 else 120000
    assert result['ready_ms']<bound, 'Restart readiness exceeded fixed tier bound'
    q.scenario('restart_readiness',**result)
    # This is the measured cohort, not the much smaller operating-drill database.
    q.run('load-logical-backup',['docker','exec',q.container,'pg_dump','-U','loom_migrator',
        '-d','loom_pg6_fixture','-Fc','-f','/backups/load.dump'],timeout=1800)
    started=time.monotonic()
    restored,_=q.start('load-restore')
    q.run('load-logical-restore',['docker','exec',restored,'pg_restore','-U','loom_migrator',
        '-d','loom_pg6_fixture','--exit-on-error','/backups/load.dump'],timeout=1800)
    env['LOOM_LOAD_RESTART_REPORT']=str(q.output/'restored.json')
    q.fixture('restored-cohort-readiness','pg6_load_restart.exs',env=env,timeout=180)
    after=retained_fingerprint(q,'retained-restored')
    assert before==after,'Restored durable payloads differ'
    q.report['retained_fingerprint']=before; q.write()
    q.scenario('cohort_logical_restore',seconds=round(time.monotonic()-started,3),expected_total=expected)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output',type=Path,required=True)
    parser.add_argument('--runs',type=int,default=1000)
    parser.add_argument('--viewers',type=int,default=8)
    parser.add_argument('--seconds',type=int,default=3600)
    parser.add_argument('--probe',action='store_true')
    parser.add_argument('--baseline',action='store_true',help='Exact D4 workload on PostgreSQL')
    args=parser.parse_args()
    if args.runs<10 or args.seconds<20 or not 0<=args.viewers<=8: parser.error('runs>=10, seconds>=20, viewers0..8')
    if args.baseline and (args.seconds!=20 or (args.runs,args.viewers) not in [(100,1),(1000,0),(1000,8)]):
        parser.error('D4 baseline requires 20 seconds and profile 100:1, 1000:0 or 1000:8')
    if not args.baseline and not args.probe and (args.runs not in (1000,10000,100000) or args.seconds!=3600 or args.viewers!=8):
        parser.error('PG-6 requires fixed 1k/10k/100k, 8 viewers, 3600 seconds; use --probe for development')
    q=PersistentPostgres(args.output,'PG-6.4 development probe' if args.probe else 'PG-6.4')
    q.report['qualification']=False
    q.report['baseline']=args.baseline
    q.report['pending_acceptance']=['all D4 profiles and fixed soak tiers on the shared final candidate']
    old=signal.signal(signal.SIGTERM,interrupted)
    try:
        q.start(); q.inventory()
        q.run('compile',['mix','compile','--warnings-as-errors'],cwd=HOST)
        q.fixture('migrate','pg6_database.exs','migrate')
        load(q,args.runs,args.viewers,args.seconds,args.baseline)
        restart_and_restore(q,args.runs,args.seconds,args.baseline)
        q.finish()
    except BaseException as e:
        q.report.update(result='failed',error=q.safe(str(e))); q.write(); raise
    finally:
        q.cleanup(); signal.signal(signal.SIGTERM,old)
    print('PASS',q.output/'report.json',flush=True)


if __name__=='__main__': main()
