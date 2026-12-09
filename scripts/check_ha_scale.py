#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Batch 3: two independent BEAM candidates, owned PostgreSQL, fault injection and soak."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import gzip
import os
from pathlib import Path
import signal
import socket
import sqlite3
import subprocess
import threading
import time
import urllib.error
import urllib.request

from ha_proxy import FaultProxy
from postgres_persistent import PersistentPostgres, ROOT


def port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


def wait(fn, timeout=15):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        value = fn()
        if value:
            return value
        time.sleep(.1)
    raise RuntimeError('Condition timed out: ' + repr(fn))


class Qualification:
    def __init__(self, f, seconds):
        self.f, self.seconds = f, seconds
        self.nodes, self.proxies, self.logs = [], [], []
        self.latencies, self.counts, self.samples = [], {'a': 0, 'b': 0}, []
        self.lock = threading.Lock()
        self.effects = sqlite3.connect(f.output/'effects.sqlite', check_same_thread=False)
        self.effects.execute('CREATE TABLE effects(id TEXT PRIMARY KEY, app TEXT NOT NULL)')
        self.generations = []

    def start_node(self, i):
        if i == len(self.nodes):
            proxy = FaultProxy(('127.0.0.1', int(self.f.env['LOOM_PG_PORT'])))
            self.proxies.append(proxy)
            self.nodes.append({'port': port(), 'status': self.f.output/f'node-{i}-status.json', 'starts': 0})
        node = self.nodes[i]
        node['starts'] += 1
        log = open(self.f.output/f'node-{i}-{node["starts"]}.log', 'w')
        self.logs.append(log)
        env = self.f.env | {'MIX_ENV': 'test', 'LOOM_HA_PG_PORT': str(self.proxies[i].server_address[1]),
                           'LOOM_HA_HTTP_PORT': str(node['port']), 'LOOM_HA_STATUS': str(node['status'])}
        node['process'] = subprocess.Popen(['mix', 'run', '--no-compile', 'scripts/qualify_ha_node.exs'],
            cwd=ROOT/'packages/loom_server', env=env, stdin=subprocess.PIPE, stdout=log, stderr=subprocess.STDOUT,
            text=True, start_new_session=True)

    def stop_node(self, i):
        p = self.nodes[i]['process']
        if p.poll() is None:
            os.killpg(p.pid, signal.SIGKILL)
            p.wait(timeout=5)

    def request(self, i, path, body=None, token='a', expected=200, record=False, timeout=10):
        start = time.monotonic()
        req = urllib.request.Request(f'http://127.0.0.1:{self.nodes[i]["port"]}{path}',
            data=None if body is None else json.dumps(body).encode(),
            headers={'authorization': 'Bearer '+token, 'content-type': 'application/json'})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                status, value = r.status, json.load(r)
        except urllib.error.HTTPError as e:
            status, value = e.code, json.load(e)
        if record:
            with self.lock: self.latencies.append((time.monotonic()-start)*1000)
        assert status == expected, (path, status, value)
        return value

    def ready(self, i):
        try:
            return self.request(i, '/health/ready', timeout=.4).get('ready', False)
        except (OSError, AssertionError, TimeoutError):
            return False

    def leader(self, excluding=None, timeout=15):
        def find():
            ready = [i for i in range(len(self.nodes)) if self.ready(i)]
            assert len(ready) <= 1, ('split brain readiness', ready)
            return [ready[0]] if ready and ready[0] != excluding else None
        return wait(find, timeout)[0]

    def epoch(self):
        value = int(self.f.sql('owner-epoch', "SELECT owner_epoch FROM loom.instances WHERE instance_id='ha-qualification'"))
        if self.generations: assert value > self.generations[-1]
        self.generations.append(value)
        return value

    def control(self, i, action):
        reply = self.f.output/f'control-{i}-{action}-{time.time_ns()}.json'
        p = self.nodes[i]['process']
        p.stdin.write(json.dumps({'action': action, 'reply': str(reply)})+'\n')
        p.stdin.flush()
        wait(reply.exists, 10)
        return json.loads(reply.read_text())

    def begin(self, i, key, app='a', record=False):
        def req(path, body=None, worker=False, expected=200):
            return self.request(i, path, body, app+'-worker' if worker else app, expected, record)
        command = {'command_id': key, 'host_run_id': key, 'workflow': 'ha', 'version': '1', 'input': {}}
        receipt = req('/v1/runs', command)
        # HTTP adapters wrap successes uniformly in data, if configured by the contract.
        w = receipt['workflow_id']
        assert req('/v1/runs', command) == receipt
        req('/v1/runs/'+w, expected=200)
        self.request(i, '/v1/runs/'+w, token='b' if app=='a' else 'a', expected=404, record=record)
        attempts = wait(lambda: req('/v1/worker/pending', {'workflow_id': w}, True)['attempts'], 10)
        assert len(attempts) == 1
        identity = {'workflow_id': w, 'attempt_id': attempts[0]['attempt_id'], 'claim_id': key}
        req('/v1/worker/claim', identity, True)
        req('/v1/worker/start', identity, True)
        req('/v1/worker/reserve_usage', identity | {'call_id': key, 'max_tokens': 2, 'max_microunits': 2}, True)
        with self.lock:
            self.effects.execute('INSERT INTO effects VALUES (?,?)', (key, app))
            self.effects.commit()
        return command, receipt, identity

    def finish(self, i, pending, app='a', record=False):
        command, receipt, identity = pending
        assert self.request(i, '/v1/runs', command, app, record=record) == receipt
        capture = identity | {'call_id': command['command_id'], 'microunits': 1, 'tokens': 1, 'receipt_ref': command['command_id']}
        charge = self.request(i, '/v1/worker/capture_usage', capture, app+'-worker', record=record)
        assert self.request(i, '/v1/worker/capture_usage', capture, app+'-worker', record=record) == charge
        complete = identity | {'outcome': 'completed', 'output': {'done': True}, 'receipt_ref': command['command_id']}
        result = self.request(i, '/v1/worker/complete', complete, app+'-worker', record=record)
        assert self.request(i, '/v1/worker/complete', complete, app+'-worker', record=record) == result
        wait(lambda: self.request(i, '/v1/runs/'+identity['workflow_id'], token=app, record=record)['status'] == 'completed', 10)
        with self.lock: self.counts[app] += 1

    def failover(self, name, fault, heal):
        old = self.leader()
        pending = self.begin(old, 'fault-'+name)
        started = time.monotonic()
        fault(old)
        new = self.leader(excluding=old)
        elapsed = time.monotonic()-started
        self.epoch()
        self.finish(new, pending)
        heal(old)
        # A returning candidate must not preempt the active lock holder.
        wait(lambda: self.status(old).get("last_failure") == "instance_owned", 20)
        assert self.leader() == new
        self.f.scenario(name, takeover_seconds=round(elapsed, 3), previous=old, active=new,
                        same_workflow=True, same_claim=True, effect_count=1, charge_count=1)

    def faults(self):
        self.start_node(0)
        self.start_node(1)
        first = self.leader(timeout=30)
        self.epoch()
        self.f.scenario('simultaneous-start', active=first)
        self.failover('process-death', self.stop_node, self.start_node)
        self.failover('database-partition', lambda i: self.proxies[i].change('down'), lambda i: self.proxies[i].change('up'))
        self.failover('blackhole', lambda i: self.proxies[i].change('blackhole'),
                      lambda i: (self.proxies[i].change('down'), self.proxies[i].change('up')))
        old = self.leader()
        pending = self.begin(old, 'fault-frozen-owner')
        details = self.control(old, 'freeze')
        started = time.monotonic()
        self.f.sql('terminate-frozen-session', f"SELECT pg_terminate_backend({int(details['session'])})")
        new = self.leader(excluding=old)
        self.epoch()
        rejected = self.control(old, 'stale_write')
        assert 'stale_owner' in rejected['result'], rejected
        self.finish(new, pending)
        self.control(old, 'resume')
        wait(lambda: self.status(old).get("last_failure") == "instance_owned", 20)
        self.f.scenario('frozen-stale-owner', takeover_seconds=round(time.monotonic()-started,3), stale_write=rejected)
        self.f.run('database-outage', ['docker','stop','--time','1',self.f.container])
        wait(lambda: not any(self.ready(i) for i in range(2)), 10)
        self.f.run('database-return', ['docker','start',self.f.container])
        new = self.leader(timeout=30)
        self.epoch()
        self.finish(new, self.begin(new, 'database-return'))
        self.f.scenario('database-outage-recovery', no_ready_owner_during_outage=True)
        standby = 1-new
        self.stop_node(standby)
        self.start_node(standby)
        time.sleep(1)
        assert self.leader() == new
        self.f.scenario('standby-restart', active_unchanged=True)
        # Draining is durable and never reset by election.
        result = self.request(new, '/v1/lifecycle/service_configure', {'command_id':'drain','expected_revision':0,'state':'draining'})
        self.stop_node(new)
        other = 1-new
        wait(lambda: self.status(other).get('state') == 'active', 15)
        assert not self.ready(other)
        self.request(other, '/v1/lifecycle/service_configure', {'command_id':'reopen','expected_revision':result['revision'],'state':'open'})
        assert self.leader() == other
        self.epoch()
        self.start_node(new)
        self.f.scenario('drained-takeover', admission_stayed_closed=True)

    def status(self, i):
        try: return json.loads(self.nodes[i]['status'].read_text())
        except (FileNotFoundError, json.JSONDecodeError): return {}

    def history(self, i):
        for app in ['a','b']:
            self.request(i, '/v1/lifecycle/policy_set', {'command_id':'policy','expected_revision':0,'min_age_ms':0,
                'max_workflows':10000,'max_hot_workflows':10000,'max_history_rows':10000,'max_lifecycle_rows':50000},app)
            for batch in range(10):
                batch_id=f'history-{batch}'
                self.request(i, '/v1/lifecycle/import_open', {'command_id':batch_id,'batch_id':batch_id,'source':'soak',
                    'unit_version':'microunits-v1','expected_rows':512},app)
                for chunk in range(8):
                    rows=[{'call_id':f'history-{app}-{batch}-{chunk*64+n}','tokens':1,'microunits':1,'receipt_ref':'fixture'} for n in range(64)]
                    self.request(i, '/v1/lifecycle/import_chunk', {'command_id':f'chunk-{batch}-{chunk}','chunk_id':str(chunk),
                        'batch_id':batch_id,'rows':rows},app)
                preview=self.request(i, '/v1/lifecycle/import_preview', {'batch_id':batch_id},app)
                assert preview['complete']
                self.request(i, '/v1/lifecycle/import_activate', {'command_id':f'activate-{batch}','batch_id':batch_id,'digest':preview['digest']},app)

    def scale(self):
        i = self.leader()
        self.history(i)
        baseline = self.control(i,'gc')['memory']
        with self.lock: before=self.counts.copy()
        started=time.monotonic()
        deadline=started+self.seconds
        stop=threading.Event()
        def lane(n):
            app='a' if n%2 == 0 else 'b'
            j=0
            while time.monotonic()<deadline and not stop.is_set():
                j+=1
                self.finish(i,self.begin(i,f'load-{n}-{j}',app,True),app,True)
            return j
        with ThreadPoolExecutor(max_workers=8) as executor:
            futures=[executor.submit(lane,n) for n in range(8)]
            next_sample=started+min(60,self.seconds)
            try:
                while not all(f.done() for f in futures):
                    for f in futures:
                        if f.done(): f.result()
                    if time.monotonic()>=next_sample:
                        with self.lock: counts=self.counts.copy()
                        sample={'seconds':round(time.monotonic()-started,2),'counts':counts,'node':self.status(i)}
                        self.samples.append(sample)
                        self.f.report["scale_progress"] = self.samples
                        self.f.write()
                        print('PROGRESS',json.dumps(sample),flush=True)
                        next_sample+=60
                    time.sleep(.5)
                runs=sum(f.result() for f in futures)
            except BaseException:
                stop.set()
                raise
        elapsed=time.monotonic()-started
        retained=self.control(i,'gc')['memory']-baseline
        latencies=sorted(self.latencies)
        p95=latencies[int(len(latencies)*.95)]
        with self.lock: counts=self.counts.copy()
        for app in ['a','b']:
            usage=self.request(i,'/v1/lifecycle/status',{},app)['usage']
            assert usage['total_microunits']==5120+counts[app],usage
            assert usage['held_attempts']==0,usage
        effects=self.effects.execute('SELECT count(*) FROM effects').fetchone()[0]
        assert effects==sum(counts.values())
        for previous,current in zip([{'counts':before}]+self.samples,self.samples):
            assert all(current['counts'][app]>previous['counts'][app] for app in ['a','b'])
        result={'runs':runs,'applications':2,'submitters':8,'historical_calls':10240,'seconds':elapsed,
                'request_p95_ms':p95,'requests':len(latencies),'runs_per_second':runs/elapsed,
                'retained_memory_growth_bytes':retained,'counts':counts,'samples':self.samples,
                'duplicate_effects':0,'duplicate_charges':0,'held_attempts':0,'cross_scope_reads':0,
                'owner_epochs':self.generations,
                'thresholds':{'minimum_seconds':600,'minimum_runs':1024,'minimum_runs_per_second':2,
                    'maximum_p95_ms':2000,'maximum_retained_memory_growth_bytes':268435456}}
        passed=runs>=1024 and elapsed>=600 and runs/elapsed>=2 and p95<2000 and retained<268435456
        result['result']='passed' if passed else 'diagnostic' if self.seconds<600 else 'failed'
        (self.f.output/'request-latencies.json.gz').write_bytes(gzip.compress(json.dumps(self.latencies).encode(), mtime=0))
        (self.f.output/'scale-result.json').write_text(json.dumps(result,indent=2)+'\n')
        self.f.report['scale']=result
        self.f.write()
        assert passed or self.seconds<600, result

    def cleanup(self):
        for i in range(len(self.nodes)): self.stop_node(i)
        for p in self.proxies: p.close()
        for log in self.logs: log.close()
        self.effects.close()


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output',required=True)
    parser.add_argument('--seconds',type=int,default=600,help='Less than 600 produces diagnostic evidence only')
    args=parser.parse_args()
    assert args.seconds>0
    f=PersistentPostgres(args.output,'batch3-coordinator-ha-scale')
    q=Qualification(f,args.seconds)
    try:
        f.start(max_connections=32)
        f.inventory()
        f.fixture('schema','pg6_database.exs','migrate')
        f.run('compile',['mix','compile'],cwd=ROOT/'packages/loom_server',env={'MIX_ENV':'test'})
        f.run('ha-lifecycle', ['mix','test','test/ha_test.exs'], cwd=ROOT/'packages/loom_server',env={'MIX_ENV':'test'})
        q.faults()
        q.scale()
        q.failover("large-history-recovery", q.stop_node, q.start_node)
        f.finish()
        if args.seconds<600:
            f.report['result']='diagnostic'
            f.write()
    except BaseException as e:
        f.report.update(result='failed',error=str(e))
        f.write()
        raise
    finally:
        q.cleanup()
        f.cleanup()


if __name__=='__main__': main()
