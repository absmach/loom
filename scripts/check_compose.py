#!/usr/bin/env python3
"""Exercise the local Compose API/worker; --restart also recreates this Loom stack.

Leaves the stack, sample run and evidence in place. Never removes data volumes.
"""
import argparse
import hashlib
import json
import subprocess
import time
import urllib.error
import urllib.request
import uuid

from compose import STATE, compose, run


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--restart", action="store_true")
    args = parser.parse_args()
    config = dict(line.split("=", 1) for line in (STATE / "compose.env").read_text().splitlines())
    api = "http://127.0.0.1:" + config["LOOM_API_PORT"]
    web = "http://127.0.0.1:" + config["LOOM_DASHBOARD_PORT"]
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
    command_id = "compose-smoke-" + uuid.uuid4().hex
    command = {"command_id": command_id, "host_run_id": command_id,
               "workflow": "compose-smoke", "version": "1", "input": {"mode": "text"}}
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
    with urllib.request.urlopen(web + "/loom/runs/" + workflow_id, timeout=10) as page:
        assert page.status == 200 and workflow_id in page.read().decode()
    receipts = {p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                for p in (STATE / "worker/effects").glob("*.json")}
    assert len(receipts) >= 2, "Independent worker did not retain both sample effects"
    if args.restart:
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
    report = {"result": "passed", "workflow_id": workflow_id,
              "dashboard": web + "/loom/runs/" + workflow_id,
              "credential_separation": True, "worker_receipts": len(receipts),
              "worker_detected_service_loss": args.restart,
              "container_recreation_verified": args.restart}
    (STATE / "smoke-report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
