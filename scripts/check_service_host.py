#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Cold-VM service/worker qualification inside check_postgres_server's owned database."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import secrets
import signal
import socket
import subprocess
import time
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    output = parser.parse_args().output.resolve()
    if os.environ.get("LOOM_SERVER_PG_TEST") != "1":
        raise SystemExit("Only run inside scripts/check_postgres_server.py's owned fixture")
    output.mkdir(parents=True, exist_ok=False)
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    app_token, worker_token = secrets.token_hex(24), secrets.token_hex(24)
    env = dict(os.environ)
    env.update(LOOM_INSTANCE_ID="service-fixture-" + secrets.token_hex(8),
               LOOM_HTTP_PORT=str(port), LOOM_PG_HOST="127.0.0.1",
               LOOM_PG_PORT=env["LOOM_PG_TEST_PORT"], LOOM_PG_DATABASE="loom_pg_server",
               LOOM_PG_USERNAME="loom_runtime", LOOM_PG_PASSWORD=env["LOOM_PG_TEST_RUNTIME_PASSWORD"],
               LOOM_PG_TLS="local", LOOM_APP_TOKEN=app_token, LOOM_WORKER_TOKEN=worker_token,
               MIX_ENV="prod", MIX_DEPS_PATH=str(ROOT / "packages/loom_server/deps"),
               ERL_FLAGS="+S 4:4", HEX_OFFLINE="1", LOOM_TRACE_FILE=str(output / "server-traces.jsonl"))
    credential_file = output / "credentials.json"
    env["LOOM_CREDENTIAL_FILE"] = str(credential_file)

    def credentials(application_token):
        rows = []
        for token, actor, roles in [(application_token, "application", ["application", "operator"]), (worker_token, "worker", ["worker"])]:
            rows.append({"token_sha256": hashlib.sha256(token.encode()).hexdigest(),
                         "scope": {"application": "fixture", "tenant": "fixture", "resource": "runs"},
                         "actor": {"id": actor, "authority_ref": "fixture-v1"}, "roles": roles,
                         "workflows": [[name, "1"] for name in ["fixture-code", "fixture-text", "fixture-integrated"]]})
        staging = credential_file.with_suffix(".new")
        staging.write_text(json.dumps({"version": 1, "credentials": rows}))
        os.chmod(staging, 0o600)
        staging.replace(credential_file)

    credentials(app_token)
    base = f"http://127.0.0.1:{port}"
    host = None
    fleet = None
    report = {"result": "running", "server_vms": 0, "worker_vms": 0, "fleet_worker_vms": 0, "checks": []}

    def run(name, command, cwd, process_env=env):
        p = subprocess.run(command, cwd=cwd, env=process_env, capture_output=True, text=True, timeout=180)
        text = p.stdout + p.stderr
        for secret in [app_token, worker_token, env["LOOM_PG_PASSWORD"]]:
            text = text.replace(secret, "[REDACTED]")
        (output / (name + ".log")).write_text(text)
        if p.returncode:
            raise RuntimeError(f"{name} failed (see its log)")

    def request(path, body=None):
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(base + path, data=data, headers={
            "Authorization": "Bearer " + app_token, "Content-Type": "application/json",
            "traceparent": "00-11111111111111111111111111111111-2222222222222222-01"})
        with urllib.request.urlopen(req, timeout=5) as response:
            return json.load(response)

    def until(fn):
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            try:
                value = fn()
                if value:
                    return value
            except (OSError, urllib.error.URLError):
                pass
            time.sleep(.05)
        raise RuntimeError("fixture condition timed out")

    def start():
        nonlocal host
        report["server_vms"] += 1
        log = open(output / f"server-{report['server_vms']}.log", "w")
        release = ROOT / "examples/service_host/_build/prod/rel/service_host/bin/service_host"
        host = subprocess.Popen([str(release), "start"], env=env, stdout=log, stderr=subprocess.STDOUT,
                                start_new_session=True)
        log.close()
        until(lambda: request("/v1/capabilities"))

    def stop(hard=False):
        nonlocal host
        if host is not None:
            if host.poll() is None:
                os.killpg(host.pid, signal.SIGKILL if hard else signal.SIGTERM)
                try:
                    host.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    os.killpg(host.pid, signal.SIGKILL)
                    host.wait(timeout=5)
            host = None

    def submit(name, mode):
        body = {"command_id": name, "host_run_id": name, "workflow": "fixture-" + mode,
                "version": "1", "input": {"mode": mode}}
        return request("/v1/runs", body)["workflow_id"], body

    def worker(run_id, name, mode):
        report["worker_vms"] += 1
        worker_env = dict(env, MIX_ENV="dev", MIX_DEPS_PATH=str(ROOT / "packages/loom_client/deps"),
                          LOOM_FIXTURE_URL=base, LOOM_WORKER_RUN=run_id,
                          LOOM_WORKER_CHECKPOINT=str(output / (name + ".json")), LOOM_WORKER_MODE=mode)
        run("worker-" + str(report["worker_vms"]), ["mix", "run", str(ROOT / "examples/service_host/worker.exs")],
            ROOT / "packages/loom_client", worker_env)
        return json.loads((output / (name + ".json")).read_text())

    def start_fleet():
        nonlocal fleet
        report["fleet_worker_vms"] += 1
        ready = output / "fleet.ready"
        ready.unlink(missing_ok=True)
        fleet_env = dict(env, MIX_ENV="dev", MIX_DEPS_PATH=str(ROOT / "packages/loom_client/deps"),
                         LOOM_FIXTURE_URL=base, LOOM_FLEET_JOURNAL=str(output / "fleet-journal"),
                         LOOM_FLEET_EFFECTS=str(output / "fleet-effects"), LOOM_FLEET_READY=str(ready),
                         LOOM_TRACE_FILE=str(output / "worker-traces.jsonl"),
                         LOOM_TRACE_SDK_EBIN=str(ROOT / "examples/service_host/_build/prod/lib/opentelemetry/ebin"))
        log = open(output / f"fleet-{report['fleet_worker_vms']}.log", "w")
        fleet = subprocess.Popen(["mix", "run", str(ROOT / "examples/service_host/fleet_worker.exs")],
            cwd=ROOT / "packages/loom_client", env=fleet_env, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        log.close()
        until(ready.exists)

    def stop_fleet(hard=False):
        nonlocal fleet
        if fleet is not None:
            if fleet.poll() is None:
                os.killpg(fleet.pid, signal.SIGKILL if hard else signal.SIGTERM)
                try:
                    fleet.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    os.killpg(fleet.pid, signal.SIGKILL)
                    fleet.wait(timeout=5)
            fleet = None

    def interrupt(signum, _frame):
        raise RuntimeError(f"service qualification interrupted by signal {signum}")

    previous = {sig: signal.signal(sig, interrupt) for sig in [signal.SIGTERM, signal.SIGINT, signal.SIGALRM]}
    signal.alarm(240)  # Leave time for VM cleanup before the outer runner's timeout.
    try:
        run("release", ["mix", "release", "--overwrite"], ROOT / "examples/service_host")
        start()
        assert request("/health/live") == {"live": True}
        assert request("/health/ready") == {"ready": True}
        replacement = secrets.token_hex(24)
        credentials(replacement)
        try:
            request("/v1/capabilities")
            raise RuntimeError("revoked release credential remained valid")
        except urllib.error.HTTPError as error:
            assert error.code == 401
        app_token = replacement
        assert request("/v1/capabilities")["api_version"] == "1"
        drained = request("/v1/lifecycle/service_configure", {"command_id": "release-drain", "expected_revision": 0, "state": "draining"})
        assert drained["state"] == "draining"
        try:
            request("/health/ready")
            raise RuntimeError("drained service remained ready")
        except urllib.error.HTTPError as error:
            assert error.code == 503
        request("/v1/lifecycle/service_configure", {"command_id": "release-open", "expected_revision": 1, "state": "open"})
        report["checks"] += ["packaged credential rotation and immediate revocation", "packaged live/ready probes and durable drain"]
        code, body = submit("code", "code")
        saved = worker(code, "code-first", "prepare")
        before = request(f"/v1/runs/{code}/events")["events"]
        stop(hard=True)
        start()
        assert request("/v1/runs", body)["workflow_id"] == code
        until(lambda: request(f"/v1/runs/{code}")["status"] == "suspended")
        assert request(f"/v1/runs/{code}/events")["events"][:len(before)] == before
        worker(code, "code-first", "recover")
        receipt = json.loads((output / "code-first.json.reply").read_text())
        assert receipt["requires_reconciliation"]
        stop(hard=True)
        start()
        worker(code, "code-first", "recover")
        assert json.loads((output / "code-first.json.reply").read_text()) == receipt
        attempt = saved["identity"]["attempt_id"]
        snapshot = request(f"/v1/runs/{code}")
        request(f"/v1/runs/{code}/reconcile", {"command_id": "inspect", "expected_revision": snapshot["revision"],
                "step_id": "draft", "attempt_id": attempt})
        until(lambda: request(f"/v1/runs/{code}/steps/draft/attempts/{attempt}")["status"] == "completed")
        snapshot = request(f"/v1/runs/{code}")
        request(f"/v1/runs/{code}/resume", {"command_id": "resume", "expected_revision": snapshot["revision"]})
        worker(code, "code-second", "run")
        until(lambda: request(f"/v1/runs/{code}")["status"] == "completed")
        text, _ = submit("text", "text")
        worker(text, "text-first", "run")
        worker(text, "text-second", "run")
        until(lambda: request(f"/v1/runs/{text}")["status"] == "completed")
        effects = list(output.glob("*.effect"))
        assert len(effects) == 4
        operation_ids = [json.loads(p.read_text())["operation_id"] for p in effects]
        assert len(set(operation_ids)) == 4
        report["checks"] = ["release startup", "hard coordinator loss twice", "cold command replay",
            "retained HTTP event replay", "durable worker claim/start", "lost completion reply replay",
            "late evidence without automatic continuation", "explicit inspection/resume",
            "continuous remote dependency progress", "coding and non-coding consumers", "four unique fixture effects"]
        # New opt-in profile: the runtime discovers work without supplied run IDs.
        stop()
        env["LOOM_REMOTE_RECOVERY"] = "reattach"
        start()
        start_fleet()
        body = {"command_id": "fleet-code", "host_run_id": "fleet-code", "workflow": "fixture-code",
                "version": "1", "input": {"mode": "code", "pause_after_effect": True}}
        run_id = request("/v1/runs", body)["workflow_id"]
        until(lambda: len(list((output / "fleet-effects").glob("*.effect"))) == 1)
        journal = json.loads((output / "fleet-journal/journal.json").read_text())
        entry = next(iter(journal["entries"].values()))
        assert entry["phase"] == "executing"
        attempt_id = entry["identity"]["attempt_id"]
        stop(hard=True)
        start()
        until(lambda: any(e["type"] == "workflow_reattached" for e in request(f"/v1/runs/{run_id}/events")["events"]))
        assert request(f"/v1/runs/{run_id}/steps/draft/attempts/{attempt_id}")["status"] == "running"
        stop_fleet(hard=True)
        start_fleet()
        until(lambda: request(f"/v1/runs/{run_id}")["status"] == "completed")
        text_id, _ = submit("fleet-text", "text")
        until(lambda: request(f"/v1/runs/{text_id}")["status"] == "completed")
        assert len(list((output / "fleet-effects").glob("*.effect"))) == 4
        body = {"command_id": "fleet-cancel", "host_run_id": "fleet-cancel", "workflow": "fixture-code",
                "version": "1", "input": {"mode": "code", "hold_until_cancel": True}}
        cancel_id = request("/v1/runs", body)["workflow_id"]
        until((output / "fleet-effects/holding.json").exists)
        snapshot = request(f"/v1/runs/{cancel_id}")
        request(f"/v1/runs/{cancel_id}/cancel", {"command_id": "cancel", "expected_revision": snapshot["revision"], "reason": "fixture cleanup"})
        until(lambda: request(f"/v1/runs/{cancel_id}")["status"] == "cancelled")
        assert (output / "fleet-effects/cleaned.json").exists()
        report["checks"] += ["scoped runtime discovery", "same-attempt coordinator reattachment", "hard worker VM loss",
            "exclusive journal recovery through inspect only", "four fleet effects without duplicate execution", "observed cancellation cleanup"]
        until(lambda: len(request("/v1/workers")["workers"]) == 1)
        integrated_body = {"command_id": "integrated", "host_run_id": "integrated", "workflow": "fixture-integrated",
                           "version": "1", "input": {"mode": "integrated"}}
        integrated = request("/v1/runs", integrated_body)["workflow_id"]
        # Stop after the second generator's durable effect/usage, before its reply.
        until(lambda: len(list((output / "fleet-effects").glob("*.effect"))) == 7)
        stop(hard=True)
        start()
        stop_fleet(hard=True)
        start_fleet()
        def waiting_review():
            run = request(f"/v1/runs/{integrated}")
            return run if any(step["status"] == "waiting_signal" for step in run["steps"]) else False
        before = until(waiting_review)
        child = next(step["child_workflow_id"] for step in before["steps"] if step["id"] == "child")
        child_run = request(f"/v1/runs/{child}")
        attempts = [a for step in child_run["steps"] for a in step["attempts"]]
        assert len(attempts) == 4
        assert sum(a["budget"]["usage_microunits"] for a in attempts) == 28
        deadline = next(step["wait_deadline_unix_ms"] for step in before["steps"] if step["id"] == "review")
        stop_fleet()
        stop(hard=True)
        start()
        assert request("/v1/workers")["workers"] == []
        after = until(waiting_review)
        assert next(step["wait_deadline_unix_ms"] for step in after["steps"] if step["id"] == "review") == deadline
        signal_body = {"command_id": "reviewed", "expected_revision": after["revision"], "step_id": "review",
                       "signal_name": "reviewed", "value": {"approved": True}}
        # Bootstrap may advance the revision after the listener becomes ready.
        # Re-review only a still-identical wait; never change accepted command bytes.
        for retry in range(10):
            try:
                signal_reply = request(f"/v1/runs/{integrated}/signals", signal_body)
                break
            except urllib.error.HTTPError as conflict:
                body = json.load(conflict)
                if conflict.code != 409 or body.get("error", {}).get("code") != "stale_revision" or retry == 9:
                    raise
                reviewed = until(waiting_review)
                wait = next(step for step in reviewed["steps"] if step["id"] == "review")
                assert wait["wait_deadline_unix_ms"] == deadline and wait["signal_name"] == "reviewed"
                signal_body["expected_revision"] = reviewed["revision"]
        assert request(f"/v1/runs/{integrated}/signals", signal_body) == signal_reply
        gated = until(lambda: (r if any(x["status"] == "waiting_gate" for x in r["steps"]) else False)
                      if (r := request(f"/v1/runs/{integrated}")) else False)
        gate = next(x["gate"] for x in gated["steps"] if x["id"] == "approve")
        decision = {key: gate[key] for key in ["gate_id", "candidate_digest", "evidence_digest", "policy_version"]}
        decision.update(command_id="approve", expected_revision=gated["revision"], decision="approve", receipt_ref="fixture:approval")
        request(f"/v1/runs/{integrated}/gate-decisions", decision)
        start_fleet()
        until(lambda: request(f"/v1/runs/{integrated}")["status"] == "completed")
        assert request("/v1/runs", integrated_body)["workflow_id"] == integrated
        until(lambda: len(request("/v1/workers")["workers"]) == 1)
        def traces():
            return [json.loads(line) for name in ["server-traces.jsonl", "worker-traces.jsonl"]
                    for line in (output / name).read_text().splitlines()]
        spans = until(lambda: (rows if any(x["name"] == "fixture.downstream" for x in rows) else False)
                      if (rows := traces()) else False)
        for name in ["loom.http", "loom.dispatch", "loom.worker.execute", "fixture.downstream"]:
            assert any(x["name"] == name and x["trace"] == "11111111111111111111111111111111" for x in spans), name
        assert any(x["name"] == "loom.worker.recover" and x["links"] == 1 for x in spans)
        report["checks"] += ["cold trace propagation and recovery link", "presence cleared and republished across restart",
            "child bounded loop and four stable usage captures", "hard restart inside second loop iteration without duplicate calls", "ancestor usage total 28", "durable signal deadline after hard restart",
            "idempotent HTTP signal", "evidence-bound approval before publish", "original submission replay after completion"]
        report["result"] = "passed"
    except Exception as error:
        report["result"] = "failed"
        report["error"] = str(error)
        if "integrated" in locals():
            try:
                snapshot = request(f"/v1/runs/{integrated}")
                (output / "integrated-failure.json").write_text(json.dumps(snapshot, indent=2))
                for step in snapshot["steps"]:
                    if step.get("child_workflow_id"):
                        child_snapshot = request("/v1/runs/" + step["child_workflow_id"])
                        (output / "child-failure.json").write_text(json.dumps(child_snapshot, indent=2))
                journal = json.loads((output / "fleet-journal/journal.json").read_text())
                for entry in journal["entries"].values():
                    req = urllib.request.Request(base + "/v1/worker/claim", data=json.dumps(entry["identity"]).encode(),
                        headers={"Authorization": "Bearer " + worker_token, "Content-Type": "application/json"})
                    try:
                        with urllib.request.urlopen(req, timeout=5) as response:
                            (output / "claim-diagnostic.json").write_bytes(response.read())
                    except urllib.error.HTTPError as claim_error:
                        (output / "claim-diagnostic.json").write_bytes(claim_error.read())
            except Exception:
                pass
    finally:
        signal.alarm(0)
        stop_fleet()
        stop()
        for sig, handler in previous.items():
            signal.signal(sig, handler)
        (output / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report), flush=True)
    raise SystemExit(0 if report["result"] == "passed" else 1)


if __name__ == "__main__":
    main()
