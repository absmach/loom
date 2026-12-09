#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Exercise the local Compose stack; --restart also recreates this Loom stack.

Leaves the stack, sample run and evidence in place. Never removes data volumes.

On a stack started with `--workflows scripts/fixtures/durable_server/workflows` it runs
that folder's workflow instead, with a Python worker, and restarts the database during a
call.
"""
import argparse
import hashlib
import http.cookiejar
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

from compose import ROOT, STATE, compose, run

FIXTURE = ROOT / "scripts/fixtures/durable_server"


def signed_in(api):
    """A browser in which the stack's first user has signed in."""
    browser = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
    with browser.open(api + "/loom", timeout=10) as page:
        assert "/sign-in" in page.url, "The dashboard opened without signing in"
        csrf = re.search(r'name="csrf-token" content="([^"]+)"', page.read().decode()).group(1)
    users = [line.split() for line in (STATE / "access/users").read_text().splitlines() if not line.startswith("#")]
    form = urllib.parse.urlencode({"_csrf_token": csrf, "to": "/loom", "token": users[0][2]}).encode()
    with browser.open(api + "/sign-in", form, timeout=10) as page:
        assert page.url == api + "/loom", page.url
    return browser


def own_workflow(api, browser, request):
    """A mounted folder's run survives a database restart in the middle of a call."""
    with tempfile.TemporaryDirectory(dir=STATE) as directory:
        log, gates = Path(directory) / "calls.log", Path(directory) / "gates"
        gates.mkdir()
        log.touch()
        made = lambda key: sum(line.split()[1::2] == ["call", key] for line in log.read_text().splitlines())
        worker = subprocess.Popen(
            [sys.executable, str(FIXTURE / "worker.py")],
            env=dict(os.environ, LOOM_URL=api, CALL_LOG=str(log), GATES=str(gates),
                     LOOM_WORKER_TOKEN_FILE=str(STATE / "worker.token")))
        try:
            command_id = "compose-folder-" + uuid.uuid4().hex
            run_id = request("/v1/runs", {"command_id": command_id, "host_run_id": command_id, "workflow": "research",
                                          "version": "1", "input": {"name": command_id, "gate": "open"}})["workflow_id"]
            deadline = time.monotonic() + 120
            while not made("hold"):
                assert time.monotonic() < deadline, log.read_text()
                time.sleep(.1)
            # Loom loses the database, exits, and Docker starts it again.
            run(compose("restart", "postgres"))
            (gates / "open").touch()
            while True:
                try:
                    snapshot = request("/v1/runs/" + run_id)
                except (AssertionError, OSError, ValueError):
                    snapshot = {"status": "unreachable"}
                if snapshot["status"] == "completed":
                    break
                assert snapshot["status"] not in {"failed", "cancelled", "suspended"}, snapshot
                assert time.monotonic() < deadline, snapshot
                time.sleep(.3)
            assert made("plan") == 1, log.read_text()
        finally:
            worker.kill()
            worker.wait()
    container = subprocess.check_output(compose("ps", "-q", "loom"), text=True).strip()
    restarts = subprocess.check_output(["docker", "inspect", "--format", "{{.RestartCount}}", container], text=True)
    assert int(restarts) > 0, "Loom kept running without its database"
    deadline = time.monotonic() + 60
    while True:
        try:
            with browser.open(api + "/loom/runs/" + run_id, timeout=10) as page:
                assert page.status == 200 and "research" in page.read().decode()
                return run_id
        except OSError:
            assert time.monotonic() < deadline
            time.sleep(.5)


def sample(api, browser, request, restart):
    """The sample workflow runs on the stack's own worker, and is kept when it is restarted."""
    command_id = "compose-smoke-" + uuid.uuid4().hex
    command = {"command_id": command_id, "host_run_id": command_id,
               "workflow": "sample-quick", "version": "1", "input": {"title": "Smoke"}}
    accepted = request("/v1/runs", command)
    workflow_id = accepted["workflow_id"]
    path = "/v1/runs/" + workflow_id
    deadline = time.monotonic() + 60
    while True:
        snapshot = request(path)
        if snapshot["status"] == "completed":
            break
        assert snapshot["status"] not in {"failed", "cancelled", "suspended"}, snapshot
        assert time.monotonic() < deadline, snapshot
        time.sleep(.3)
    attempts = request(path + "/attempts")
    # Observation time changes on every read; retained attempts must not.
    attempts.pop("as_of_unix_ms", None)
    events = request(path + "/events")
    assert request("/v1/runs", command)["workflow_id"] == workflow_id
    with browser.open(api + "/loom/runs/" + workflow_id, timeout=10) as page:
        assert page.status == 200 and workflow_id in page.read().decode()
    receipts = {p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                for p in (STATE / "worker/effects").glob("*.json")}
    assert len(receipts) >= 2, "Independent worker did not retain both sample effects"
    if restart:
        worker_id = subprocess.check_output(compose("ps", "-q", "worker"), text=True).strip()
        health = json.loads(subprocess.check_output(
            ["docker", "inspect", "--format", "{{json .Config.Healthcheck.Test}}", worker_id], text=True))
        assert health[0] == "CMD-SHELL"
        run(compose("stop", "loom"))
        probe = subprocess.run(compose("exec", "-T", "worker", "/bin/sh", "-c", health[1]),
                               capture_output=True)
        assert probe.returncode != 0, "Worker health did not detect the unavailable Loom API"
        run(compose("down"))
        run(compose("up", "-d", "--no-build", "--wait", "--wait-timeout", "90", "loom", "worker"))
        assert request(path)["status"] == "completed"
        reopened_attempts = request(path + "/attempts")
        reopened_attempts.pop("as_of_unix_ms", None)
        assert reopened_attempts == attempts
        assert request(path + "/events") == events
        assert request("/v1/runs", command)["workflow_id"] == workflow_id
        for name, digest in receipts.items():
            assert hashlib.sha256((STATE / "worker/effects" / name).read_bytes()).hexdigest() == digest
    return {"workflow_id": workflow_id, "dashboard": api + "/loom/runs/" + workflow_id,
            "worker_receipts": len(receipts), "worker_detected_service_loss": restart,
            "container_recreation_verified": restart}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--restart", action="store_true")
    args = parser.parse_args()
    config = dict(line.split("=", 1) for line in (STATE / "compose.env").read_text().splitlines())
    api = "http://127.0.0.1:" + config["LOOM_API_PORT"]
    app = (STATE / "app.token").read_text().strip()
    worker = (STATE / "worker.token").read_text().strip()

    def request(path, body=None, token=app, expected=200):
        headers = {"Authorization": "Bearer " + token, "Content-Type": "application/json"}
        req = urllib.request.Request(api + path, headers=headers,
                                     data=None if body is None else json.dumps(body).encode())
        try:
            response = urllib.request.urlopen(req, timeout=10)
        except urllib.error.HTTPError as error:
            response = error
        with response:
            data = json.loads(response.read())
            assert response.status == expected, (path, response.status, data)
            return data

    request("/health/ready")
    request("/v1/runs", token="invalid", expected=401)
    request("/v1/runs", token=worker, expected=403)
    request("/v1/worker/discover", body={}, expected=403)
    browser = signed_in(api)
    report = {"result": "passed", "credential_separation": True}
    if config.get("LOOM_WORKFLOWS") == str(FIXTURE / "workflows"):
        report["mounted_folder_run"] = own_workflow(api, browser, request)
    else:
        report.update(sample(api, browser, request, args.restart))
    (STATE / "smoke-report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
