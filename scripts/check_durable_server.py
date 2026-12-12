#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Run the durable server (packages/loom_service) as a release on its own PostgreSQL
container, with Python workers, and kill things in the middle of runs.

Each scenario checks that its runs complete and that no call runs again once its result
was recorded. Needs Docker, Elixir and the loom_service dependencies. --image NAME tests
a built Docker image (docker/Dockerfile, target server) instead of the release.
--browser also uses its dashboard in Chromium (CHROMIUM_PATH), with Playwright from
`npm ci` in packages/loom_dashboard. --upgrade-from REF first runs the release of an
older version (a git tag such as v0.4.0), leaves a run in the middle of a call, and
upgrades to this one: the migration, then the new server, which finishes the run.
"""
import argparse
import http.cookiejar
import json
import os
from pathlib import Path
import random
import re
import secrets
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
PACKAGE = ROOT / "packages/loom_service"
FIXTURE = ROOT / "scripts/fixtures/durable_server"
POSTGRES = "postgres:18.6@sha256:86c951e05bf56c93d95d397747fb8820ac76cc3bedb78f43abd83eedbe3666ae"
sys.path.insert(0, str(ROOT / "packages/loom_python/src"))

from loom_worker import Client, LoomError  # noqa: E402
from loom_worker.client import TransportError  # noqa: E402


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def until(condition, timeout=60, what="condition"):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = condition()
        if value:
            return value
        time.sleep(0.05)
    raise AssertionError(f"timed out waiting for {what}")


class Check:
    def __init__(self, output, image=None):
        self.output, self.image, self.package = output, image, PACKAGE
        self.name = "loom-durable-check-" + secrets.token_hex(6)
        self.pg_port, self.port = free_port(), free_port()
        self.admin, self.runtime = secrets.token_hex(24), secrets.token_hex(24)
        self.server, self.workers, self.starts = None, [], 0
        self.log, self.gates = output / "calls.log", output / "gates"
        self.gates.mkdir()
        self.log.touch()
        self.workflows = output / "workflows"
        self.workflows.mkdir()
        for file in (FIXTURE / "workflows").iterdir():
            (self.workflows / file.name).write_bytes(file.read_bytes())
        self.tokens = {kind: self.secret(kind + ".token", secrets.token_hex(24) + "\n")
                       for kind in ("app", "worker", "operator")}
        # Of the folder `access`, so that a container sees a changed file.
        self.people = {name: (role, secrets.token_hex(24)) for name, role in
                       (("vera", "viewer"), ("milo", "member"), ("ana", "operator"))}
        (output / "access").mkdir()
        self.users = self.secret("access/users", "".join(
            f"{name} {role} {token}\n" for name, (role, token) in self.people.items()))
        self.env = {
            "PATH": os.environ["PATH"], "HOME": os.environ["HOME"], "LANG": "C.UTF-8",
            "ERL_FLAGS": "+S 2:2 +A 1", "LOOM_WORKFLOWS": str(self.workflows),
            "LOOM_APP_TOKEN_FILE": str(self.tokens["app"]),
            "LOOM_WORKER_TOKEN_FILE": str(self.tokens["worker"]),
            "LOOM_OPERATOR_TOKEN_FILE": str(self.tokens["operator"]), "LOOM_USERS_FILE": str(self.users),
            "LOOM_PG_HOST": "127.0.0.1", "LOOM_PG_PORT": str(self.pg_port), "LOOM_PG_DATABASE": "loom",
            "LOOM_PG_USERNAME": "loom_runtime", "LOOM_PG_TLS": "local",
            "LOOM_PG_PASSWORD_FILE": str(self.secret("runtime.password", self.runtime + "\n")),
            "LOOM_HTTP_PORT": str(self.port)}
        self.client = Client(f"http://127.0.0.1:{self.port}", lambda: self.tokens["app"].read_text().split()[0],
                             timeout=5)

    def secret(self, name, value):
        path = self.output / name
        path.touch(mode=0o600)
        path.write_text(value)
        return path

    # The database, kept in a volume so it survives its own restart.
    def start_database(self):
        subprocess.run(
            ["docker", "run", "-d", "--name", self.name, "--memory", "512m", "-p", f"127.0.0.1:{self.pg_port}:5432",
             "-e", "POSTGRES_USER=loom_migrator", "-e", "POSTGRES_PASSWORD", "-e", "POSTGRES_DB=loom",
             "-e", "LOOM_PG_RUNTIME_PASSWORD", "-v", self.name + ":/var/lib/postgresql",
             "-v", f"{ROOT}/examples/postgres/init.sh:/docker-entrypoint-initdb.d/10-loom.sh:ro", POSTGRES],
            env=dict(os.environ, POSTGRES_PASSWORD=self.admin, LOOM_PG_RUNTIME_PASSWORD=self.runtime),
            check=True, stdout=subprocess.DEVNULL)
        self.database_ready()

    def database_ready(self):
        # Over TCP: while it initializes, the image only listens on its socket.
        until(lambda: subprocess.run(["docker", "exec", self.name, "pg_isready", "-h", "127.0.0.1", "-U",
                                      "loom_migrator", "-d", "loom"], capture_output=True).returncode == 0,
              what="the database")

    def command(self, *args, env=None):
        env = dict(self.env, **(env or {}))
        if not self.image:
            return [str(self.package / "_build/prod/rel/loom/bin" / args[0]), *args[1:]], env
        flags = []
        for key, value in env.items():
            if key.startswith(("LOOM_", "ERL_")):
                flags += ["-e", f"{key}={value}"]
        return ["docker", "run", "--rm", "--network", "host", "--user", f"{os.getuid()}:{os.getgid()}", *flags,
                "-v", f"{self.output}:{self.output}:ro", "--name", f"{self.name}-server", self.image,
                *([] if args == ("loom", "start") else [f"bin/{args[0]}", *args[1:]])], env

    def migrate(self):
        admin = {"LOOM_PG_ADMIN_USERNAME": "loom_migrator",
                 "LOOM_PG_ADMIN_PASSWORD_FILE": str(self.secret("admin.password", self.admin + "\n"))}
        command, env = self.command("migrate", env=admin)
        result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=120)
        assert result.returncode == 0, result.stdout + result.stderr
        return result.stdout.strip()

    def ready(self):
        try:
            return self.client.request("GET", "/health/ready", timeout=2)["ready"]
        except (LoomError, TransportError):
            return False

    def start_server(self):
        self.starts += 1
        command, env = self.command("loom", "start")
        with open(self.output / f"server-{self.starts}.log", "w") as log:
            self.server = subprocess.Popen(command, env=env, stdout=log, stderr=subprocess.STDOUT,
                                           start_new_session=True)

        def up():
            assert self.server.poll() is None, f"the server exited; see server-{self.starts}.log"
            return self.ready()
        until(up, what="the server")

    def kill_server(self):
        if self.image:
            subprocess.run(["docker", "kill", "-s", "KILL", f"{self.name}-server"], check=True, capture_output=True)
        else:
            os.killpg(self.server.pid, signal.SIGKILL)
        self.server.wait(timeout=20)

    def start_worker(self):
        env = dict(os.environ, LOOM_URL=self.client.url, CALL_LOG=str(self.log), GATES=str(self.gates),
                   LOOM_WORKER_TOKEN_FILE=str(self.tokens["worker"]))
        with open(self.output / "workers.log", "a") as log:
            worker = subprocess.Popen([sys.executable, str(FIXTURE / "worker.py")], env=env, stdout=log, stderr=log)
        self.workers.append(worker)
        return worker

    def kill_workers(self):
        for worker in self.workers:
            worker.kill()
            worker.wait(timeout=10)
        self.workers = []

    def submit(self, name, **asked):
        return self.client.submit(name, "research", "1", {"name": name, **asked})

    def calls(self, run):
        return [(float(at), event, key) for at, event, run_id, key in
                (line.split() for line in self.log.read_text().splitlines()) if run_id == run]

    def made(self, run, key):
        return [at for at, event, k in self.calls(run) if event == "call" and k == key]

    def calling(self, run, key, times=1):
        return until(lambda: len(self.made(run, key)) >= times, what=f"call {key} of {run}")

    def open(self, gate):
        (self.gates / gate).touch()

    def completed(self, run, timeout=90):
        def done():
            try:
                snapshot = self.client.get_run(run)
            except TransportError:
                return None
            assert snapshot["status"] not in {"failed", "cancelled", "suspended"}, json.dumps(snapshot, indent=1)
            return snapshot if snapshot["status"] == "completed" else None
        snapshot = until(done, timeout, f"run {run}")
        # A recorded call never runs again.
        recorded = set()
        for _, event, key in self.calls(run):
            assert not (event == "call" and key in recorded), f"{key} of {run} ran again after it was recorded"
            if event == "recorded":
                recorded.add(key)
        assert recorded == {"plan", "limited", "hold", "summarize", "write"}, recorded
        entries = self.client.journal(run, "agent")["entries"]
        assert all(entry["status"] == "completed" for entry in entries), entries
        return snapshot

    # Scenarios

    def plain(self):
        run = self.submit("plain")
        self.completed(run)
        assert all(len(self.made(run, key)) == 1 for key in ("plan", "hold", "summarize", "write"))
        assert self.submit("plain") == run, "a repeated submission started another run"

    def server_killed_during_a_call(self):
        run = self.submit("server-killed", gate="server-killed")
        self.calling(run, "hold")
        self.kill_server()
        self.start_server()
        self.open("server-killed")
        self.completed(run)
        assert len(self.made(run, "plan")) == 1

    def call_finished_while_the_server_was_down(self):
        run = self.submit("down", gate="down")
        self.calling(run, "hold")
        self.kill_server()
        self.open("down")
        finished = time.monotonic()
        # The worker's report fails all its retries (0.2 + 0.4 + 0.8 s) and is kept
        # for later; the server must be back within the step's 8 s lease.
        time.sleep(2.5)
        self.start_server()
        down = time.monotonic() - finished
        assert down < 8, f"the server took {down:.1f} s to come back, past the step's 8 s lease"
        self.completed(run)
        assert all(len(self.made(run, key)) == 1 for key in ("plan", "hold", "summarize")), self.calls(run)

    def worker_killed_during_a_call(self):
        run = self.submit("worker-killed", gate="worker-killed")
        self.calling(run, "hold")
        self.kill_workers()
        killed = time.time()
        self.start_worker()
        self.calling(run, "hold", 2)
        waited = self.made(run, "hold")[1] - killed
        # Its lease_ms is 8 s; the default would have been 30 s.
        assert waited < 15, f"the step was held for {waited:.1f} s"
        self.open("worker-killed")
        self.completed(run)
        assert len(self.made(run, "plan")) == 1 and len(self.made(run, "hold")) == 2

    def both_killed_during_a_call(self):
        run = self.submit("both-killed", gate="both-killed")
        self.calling(run, "hold")
        self.kill_server()
        self.kill_workers()
        self.start_server()
        self.start_worker()
        self.open("both-killed")
        self.completed(run)
        assert len(self.made(run, "plan")) == 1

    def server_killed_while_a_call_waits(self):
        run = self.submit("limited", retry_after_ms=12_000)
        self.calling(run, "limited")
        until(lambda: self.client.get_run(run)["steps"][0]["status"] == "sleeping", what="the pause")
        self.kill_server()
        self.start_server()
        self.completed(run)
        first, second = self.made(run, "limited")
        assert 12 <= second - first < 25, f"the provider asked for 12 s, the call waited {second - first:.1f} s"

    def worker_killed_while_a_call_waits(self):
        run = self.submit("limited-worker", retry_after_ms=12_000)
        self.calling(run, "limited")
        self.kill_workers()
        self.start_worker()
        self.completed(run)
        first, second = self.made(run, "limited")
        assert second - first >= 12, f"the provider asked for 12 s, the call waited {second - first:.1f} s"

    def database_restarted_during_a_call(self):
        run = self.submit("database", gate="database")
        self.calling(run, "hold")
        subprocess.run(["docker", "restart", "-t", "20", self.name], check=True, capture_output=True)
        # The server stops with an error status, for Docker or systemd to start it again.
        status = self.server.wait(timeout=90)
        assert status != 0, "the server stopped without an error status"
        log = (self.output / f"server-{self.starts}.log").read_text()
        assert "Loom stopped: it lost its database" in log, log
        self.database_ready()
        self.start_server()
        self.open("database")
        self.completed(run)

    def stopped_and_started(self):
        run = self.submit("stopped", gate="stopped")
        self.calling(run, "hold")
        if self.image:
            subprocess.run(["docker", "stop", f"{self.name}-server"], check=True, capture_output=True)
        else:
            self.server.terminate()
        status = self.server.wait(timeout=60)
        assert status in (0, 143), f"a requested stop exited with {status}"
        assert "Loom stopped" not in (self.output / f"server-{self.starts}.log").read_text()
        self.start_server()
        self.open("stopped")
        self.completed(run)

    def storm(self, kills=8):
        seed = secrets.randbits(32)
        rng = random.Random(seed)
        print(f"    seed {seed}", flush=True)
        runs = [self.submit(f"storm-{n}", call_s=rng.uniform(0, 1.5)) for n in range(24)]
        self.start_worker()
        for _ in range(kills):
            time.sleep(rng.uniform(0.2, 4))
            what = rng.choice(["server", "workers", "both"])
            if what != "workers":
                self.kill_server()
            if what != "server":
                self.kill_workers()
                self.start_worker()
                self.start_worker()
            if what != "workers":
                self.start_server()
        for run in runs:
            self.completed(run, 180)

    def tokens_rotated(self):
        def status(token):
            try:
                Client(self.client.url, token).list_runs(limit=1)
                return 200
            except LoomError as error:
                return error.status
        old, new = self.tokens["app"].read_text().strip(), secrets.token_hex(24)
        assert (status(old), status(new), status(self.tokens["worker"].read_text().strip())) == (200, 401, 403)
        self.tokens["app"].write_text(f"{new}\n{old}\n")
        assert (status(old), status(new)) == (200, 200)
        self.tokens["app"].write_text(new + "\n")
        assert (status(old), status(new)) == (401, 200)

    def second_server_refused(self):
        command, env = self.command("loom", "start", env={"LOOM_HTTP_PORT": str(free_port())})
        if self.image:
            command[command.index("--name") + 1] += "-2"
        second = subprocess.run(command, env=env, capture_output=True, text=True, timeout=90)
        assert second.returncode == 1, "two servers own one instance"
        assert "another server is running instance loom" in second.stdout + second.stderr, second.stdout + second.stderr
        assert self.ready(), "the first server was disturbed"

    def mistakes_named(self):
        broken = self.output / "broken"
        broken.mkdir()
        (broken / "wrong.json").write_text("{")
        for change, expected in [({"LOOM_APP_TOKEN_FILE": ""}, "LOOM_APP_TOKEN_FILE is not set"),
                                 ({"LOOM_WORKFLOWS": "/none"}, "no workflows folder at /none"),
                                 ({"LOOM_WORKFLOWS": str(broken), "LOOM_INSTANCE_ID": "first"},
                                  "the workflows folder cannot be deployed: wrong.json"),
                                 ({"LOOM_PG_PORT": "1"}, "cannot open the database loom at 127.0.0.1:1"),
                                 ({"LOOM_PG_DATABASE": "postgres"}, "the database postgres at"),
                                 ({"LOOM_INSTANCE_ID": "other"}, f"port {self.port} is in use")]:
            command, env = self.command("loom", "start", env=change)
            if self.image:
                command[command.index("--name") + 1] += "-3"
            result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=60)
            text = result.stdout + result.stderr
            assert result.returncode == 1 and f"Loom cannot start: {expected}" in text, text

    # Deployments

    def definition(self, name, version="1", operation="agent.research"):
        definition = json.loads((FIXTURE / "workflows/research.json").read_text())
        definition.update(name=name, definition_version=version)
        definition["steps"][0]["operation"] = operation
        return definition

    def folder(self, status):
        """Wait until the server has dealt with the folder as it is now."""
        def settled():
            folder = self.client.deployments()["folder"]
            return folder if folder["status"] == status else None
        return until(settled, what=f"the folder to be {status}")

    def active(self):
        return {(w["name"], w["version"]) for w in self.client.deployments()["workflows"]}

    def refused(self, name, version="1"):
        try:
            self.client.submit(secrets.token_hex(8), name, version, {"name": name})
        except LoomError as error:
            return error.code == "unknown_workflow"
        return False

    def workflow_version_added(self):
        """A new version is served without a restart; a run goes on with the one it began with."""
        run, starts = self.submit("upgrade", gate="upgrade"), self.starts
        self.calling(run, "hold")
        definition = self.definition("research", "2")
        definition["steps"] = definition["steps"][1:]
        definition["steps"][0]["dependencies"] = []
        (self.workflows / "research-2.json").write_text(json.dumps(definition))
        until(lambda: ("research", "2") in self.active(), what="version 2")
        second = self.client.submit("upgrade-2", "research", "2", {"name": "upgrade-2"})
        until(lambda: self.client.get_run(second)["status"] == "completed", what="the run of version 2")
        assert self.starts == starts
        self.open("upgrade")
        self.completed(run)

    def version_removed_while_in_use(self):
        """Its file and its operation's settings go, the server is killed, and its run still finishes."""
        settings = (self.workflows / "operations.json").read_text()
        (self.workflows / "operations.json").write_text(json.dumps(
            {**json.loads(settings), "agent.extra@1": {"effect": "billable", "lease_ms": 8000}}))
        (self.workflows / "extra.json").write_text(json.dumps(self.definition("extra", operation="agent.extra")))
        until(lambda: ("extra", "1") in self.active(), what="the workflow")
        run = self.client.submit("removed", "extra", "1", {"name": "removed", "gate": "removed"})
        self.calling(run, "hold")
        (self.workflows / "extra.json").unlink()
        (self.workflows / "operations.json").write_text(settings)
        until(lambda: self.refused("extra"), what="the version to be retired")
        self.kill_server()
        self.kill_workers()
        self.start_server()
        self.start_worker()
        assert self.refused("extra"), "a restart brought a removed version back"
        self.open("removed")
        self.completed(run)

    def mistake_in_the_folder(self):
        """It changes nothing, also when the server starts with it."""
        broken = self.workflows / "broken.json"
        before = self.active()
        broken.write_text("{")
        (self.workflows / "next.json").write_text(json.dumps(self.definition("next")))
        assert "broken.json" in self.folder("refused")["problems"][0]
        assert self.active() == before
        self.kill_server()
        self.start_server()
        assert self.active() == before and "broken.json" in self.folder("refused")["problems"][0]
        self.completed(self.submit("despite-a-mistake"))
        broken.unlink()
        self.folder("deployed")
        assert self.active() == before | {("next", "1")}

    def deployed_over_the_api(self):
        operator = Client(self.client.url, self.tokens["operator"].read_text().strip(), timeout=10)
        written = [self.definition("written", operation="agent.extra")]
        for token in ("app", "worker"):
            try:
                Client(self.client.url, self.tokens[token].read_text().split()[0]).deploy(written)
                raise AssertionError(f"the {token} token deployed a workflow")
            except LoomError as error:
                assert error.status == 403, error
        assert operator.deploy(written)["deployed"][0]["name"] == "written"
        self.kill_server()  # What was answered is kept.
        self.start_server()
        run = self.client.submit("written", "written", "1", {"name": "written"})
        self.completed(run)
        assert operator.deploy(written)["deployed"] == []

    def server_killed_while_deploying(self, kills=14):
        """A deployment happened as a whole or not at all, and can be repeated."""
        seed = secrets.randbits(32)
        rng = random.Random(seed)
        print(f"    seed {seed}", flush=True)
        operator = Client(self.client.url, self.tokens["operator"].read_text().strip(), timeout=30, retries=0)
        began = time.monotonic()
        trial = [self.definition(f"trial-{k}") for k in range(40)]
        operator.deploy(trial)
        takes = time.monotonic() - began
        operator.retire([(w["name"], "1") for w in trial])
        outcomes = []
        for n in range(kills):
            workflows = [self.definition(f"batch-{n}-{k}") for k in range(40)]
            names, answers = {(w["name"], "1") for w in workflows}, []

            def deploy():
                try:
                    answers.append(operator.deploy(workflows))
                except (LoomError, TransportError):
                    pass
            thread = threading.Thread(target=deploy)
            thread.start()
            time.sleep(rng.uniform(0.2, 5) * takes)
            self.kill_server()
            thread.join()
            self.start_server()
            there = names & self.active()
            assert there in (set(), names), f"a part of a deployment: {len(there)} of {len(names)}"
            assert there or not answers, "an answered deployment was lost"
            outcomes.append("kept" if there else "absent")
            operator.deploy(workflows)
            assert names <= self.active()
            assert len(operator.retire(sorted(names))["retired"]) == len(names)
        print(f"    a deployment takes {takes * 1000:.0f} ms; after a kill "
              + ", ".join(f"{outcomes.count(o)} {o}" for o in ("absent", "kept")), flush=True)

    def person(self, name):
        token = self.people[name][1]
        return Client(self.client.url, lambda: token, timeout=5)

    def people_use_the_dashboard(self):
        """People sign in with their own token, stay signed in when the server is killed, and
        are out when their line is gone. What they do is recorded under their name."""
        def browser():
            return urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))

        def load(opener, path, form=None):
            data = urllib.parse.urlencode(form).encode() if form else None
            try:
                with opener.open(self.client.url + path, data, timeout=10) as page:
                    return page.status, page.url.removeprefix(self.client.url), page.read().decode()
            except urllib.error.HTTPError as error:
                with error:
                    return error.code, path, error.read().decode()

        def sign_in(opener, token):
            _, at, page = load(opener, "/loom")
            assert at.startswith("/sign-in"), at
            csrf = re.search(r'name="csrf-token" content="([^"]+)"', page).group(1)
            return load(opener, "/sign-in", {"_csrf_token": csrf, "to": "/loom", "token": token})

        stranger, vera = browser(), browser()
        status, _, page = sign_in(stranger, "x" * 48)
        assert status == 401 and "No user has this token" in page, (status, page)
        status, at, _ = sign_in(vera, self.people["vera"][1])
        assert (status, at) == (200, "/loom"), (status, at)

        try:
            self.person("vera").submit("by-vera", "research", "1", {"name": "by-vera"})
            raise AssertionError("a viewer started a run")
        except LoomError as error:
            assert error.status == 403, error
        run = self.person("milo").submit("by-milo", "research", "1", {"name": "by-milo"})
        self.completed(run)
        status, _, page = load(vera, "/loom/runs/" + run)
        assert status == 200 and run in page and "milo" in page, page

        self.kill_server()
        self.start_server()
        assert load(vera, "/loom/runs/" + run)[:2] == (200, "/loom/runs/" + run)
        lines = self.users.read_text()
        try:
            self.users.write_text("".join(line for line in lines.splitlines(True) if not line.startswith("vera ")))
            assert load(vera, "/loom/runs/" + run)[1].startswith("/sign-in")
        finally:
            self.users.write_text(lines)

    def dashboard_in_a_browser(self):
        restart = self.output / "restart"
        screens = self.output / "screens"
        screens.mkdir()
        self.kill_workers()  # The run must wait until someone cancels it.
        env = dict(os.environ, RESTART=str(restart))
        with open(self.output / "browser.log", "w") as log:
            browser = subprocess.Popen(["node", str(ROOT / "scripts/check_durable_dashboard.cjs"), self.client.url,
                                        str(self.users), str(screens)], env=env, stdout=log, stderr=log)
        try:
            deadline = time.monotonic() + 300
            while browser.poll() is None:
                assert time.monotonic() < deadline, "the browser check takes too long; see browser.log"
                if restart.exists():
                    self.kill_server()
                    self.start_server()
                    restart.unlink()
                time.sleep(0.05)
        finally:
            if browser.poll() is None:
                browser.kill()
        assert browser.returncode == 0, (self.output / "browser.log").read_text()
        self.start_worker()

    SCENARIOS = [plain, people_use_the_dashboard, dashboard_in_a_browser, tokens_rotated, mistakes_named, second_server_refused, server_killed_during_a_call,
                 call_finished_while_the_server_was_down, worker_killed_during_a_call, both_killed_during_a_call, server_killed_while_a_call_waits,
                 worker_killed_while_a_call_waits, stopped_and_started, database_restarted_during_a_call,
                 workflow_version_added, version_removed_while_in_use, mistake_in_the_folder, deployed_over_the_api,
                 server_killed_while_deploying, storm]

    def upgraded_in_the_middle_of_a_run(self, previous):
        """The older version's runs, one finished and one in a call, survive the upgrade."""
        new, self.package = self.package, previous
        self.start_database()
        self.migrate()
        self.start_server()
        self.start_worker()
        before = self.submit("before-upgrade")
        self.completed(before)
        run = self.submit("upgraded", gate="upgraded")
        self.calling(run, "hold")
        self.kill_server()
        self.package = new
        print(self.migrate(), flush=True)
        self.start_server()
        self.open("upgraded")
        self.completed(run)
        assert all(len(self.made(run, key)) == 1 for key in ("plan", "hold", "summarize")), self.calls(run)
        assert self.client.get_run(before)["status"] == "completed"
        assert self.submit("before-upgrade") == before, "a repeated submission started another run"

    def cleanup(self):
        self.kill_workers()
        if self.server and self.server.poll() is None:
            self.kill_server()
        subprocess.run(["docker", "rm", "-f", self.name], capture_output=True)
        subprocess.run(["docker", "volume", "rm", self.name], capture_output=True)


def build(package, log_path):
    """The service's release, in its own folder."""
    env = dict(os.environ, MIX_ENV="prod")
    with open(log_path, "w") as log:
        for command in (["mix", "deps.get"], ["mix", "release", "--overwrite"]):
            subprocess.run(command, cwd=package, env=env, check=True, stdout=log, stderr=subprocess.STDOUT)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="New directory for logs and the report")
    parser.add_argument("--image", help="Test this Docker image instead of building the release")
    parser.add_argument("--browser", action="store_true", help="Also use the dashboard in a browser")
    parser.add_argument("--only", action="append", help="Run only this scenario (repeatable)")
    parser.add_argument("--upgrade-from", metavar="REF", help="First run this older version, then upgrade")
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, mode=0o700)
    if args.upgrade_from and args.image:
        parser.error("--upgrade-from builds releases; it does not take --image")
    if not args.image:
        build(PACKAGE, output / "build.log")
    previous = None
    if args.upgrade_from:
        # A detached checkout of the older version, removed afterwards.
        previous = output / "previous"
        subprocess.run(["git", "worktree", "add", "--detach", str(previous), args.upgrade_from], cwd=ROOT,
                       check=True, capture_output=True)
        build(previous / "packages/loom_service", output / "build-previous.log")
    check = Check(output, args.image)
    report = {"result": "failed", "image": args.image, "scenarios": []}
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
    try:
        if previous:
            print("START upgraded_in_the_middle_of_a_run from", args.upgrade_from, flush=True)
            began = time.monotonic()
            check.upgraded_in_the_middle_of_a_run(previous / "packages/loom_service")
            report["upgraded_from"] = args.upgrade_from
            report["scenarios"].append({"name": "upgraded_in_the_middle_of_a_run",
                                        "seconds": round(time.monotonic() - began, 1)})
            print(f"PASS  upgraded_in_the_middle_of_a_run {time.monotonic() - began:.1f}s", flush=True)
        else:
            check.start_database()
            print(check.migrate(), flush=True)
        check.migrate()  # Repeating it is harmless.
        if not previous:
            check.start_server()
            check.start_worker()
        for scenario in Check.SCENARIOS:
            if args.only and scenario.__name__ not in args.only:
                continue
            if scenario is Check.dashboard_in_a_browser and not args.browser:
                continue
            print("START", scenario.__name__, flush=True)
            began = time.monotonic()
            scenario(check)
            report["scenarios"].append({"name": scenario.__name__, "seconds": round(time.monotonic() - began, 1)})
            print(f"PASS  {scenario.__name__} {time.monotonic() - began:.1f}s", flush=True)
        report["result"] = "passed"
    finally:
        check.cleanup()
        if previous:
            subprocess.run(["git", "worktree", "remove", "--force", str(previous)], cwd=ROOT, capture_output=True)
        (output / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    print("Durable server check passed:", output / "report.json")


if __name__ == "__main__":
    main()
