#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Qualify Atomic's independent client and offline replay against a separate Loom VM/DB.

Owns its disposable PostgreSQL container; never connects to a configured product DB.
This proves contract fixtures, not live generation/Airlock cutover.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import secrets
import re
import signal
import socket
import subprocess
import time

from check_d3_release import source_digest

ROOT = Path(__file__).resolve().parents[1]
ATOMIC_SOURCES = ["apps/atomic/lib", "apps/atomic/test", "apps/atomic/priv/repo/migrations",
                 "apps/atomic_web/lib", "apps/atomic_web/test",
                 "apps/atomic_billing/lib", "apps/atomic_workspace_controller/lib",
                 "apps/atomic_workspace_controller/test", "apps/atomic/priv/loom", "config",
                 "apps/atomic/mix.exs", "mix.exs", "mix.lock"]


def dependency_pins(atomic):
    lock = (atomic / "mix.lock").read_text()
    return {name: re.search(r'"' + name + r'": \{:git, "[^"]+", "([0-9a-f]{40})"', lock).group(1)
            for name in ("loom_client", "loom_airlock", "airlock")}


def free_port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def digest(root, directories):
    h = hashlib.sha256()
    for directory in directories:
        item = root / directory
        paths = [item] if item.is_file() else sorted(item.rglob("*"))
        for path in paths:
            if path.is_file() and path.suffix in {".ex", ".exs", ".erl", ".json", ".lock"}:
                h.update(str(path.relative_to(root)).encode() + b"\0" + path.read_bytes())
    return h.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--atomic", type=Path, default=ROOT.parent / "atomic")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--local-client", action="store_true", help="Use sibling packages instead of Atomic's pinned dependencies")
    parser.add_argument("--recovery", action="store_true", help="Exercise accounting recovery across fresh Atomic VMs and a Loom outage/restart")
    parser.add_argument("--precommit", action="store_true", help="Run Atomic's full required precommit checks on the owned database")
    parser.add_argument("--cohort", action="store_true", help="Exercise cohort acceptance and routing rollback across three fresh Atomic VMs")
    parser.add_argument("--acceptance", action="store_true", help="Exercise synthetic production acceptance, concurrent budget and revocation across four fresh VMs")
    parser.add_argument("--parity-input", type=Path, help="Validated data-only cases prepared by check_atomic_parity.py")
    parser.add_argument("--parity-only", action="store_true", help="Run only the executable parity harness")
    parser.add_argument("--cancellation", action="store_true", help="Run focused cancellation, recovery and receiver contracts")
    args = parser.parse_args()
    if args.parity_only and not args.parity_input:
        parser.error("--parity-only requires --parity-input")
    atomic, output = args.atomic.resolve(), args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    name = "loom-s7-" + secrets.token_hex(6)
    pgport, port = free_port(), free_port()
    tokens = [secrets.token_hex(24) for _ in range(3)]
    report = {"result": "running", "profile": "synthetic replay and offline product-operation contracts",
              "atomic_client": "local" if args.local_client else "pinned",
              "real_history_parity": "not_run", "real_provider_cleanup": "not_run", "real_provider_cost": "not_run",
              "production_cutover": False, "provider_calls": 0, "steps": [], "cleanup": "pending"}
    atomic_sources = ATOMIC_SOURCES
    report["atomic_source_sha256"] = digest(atomic, atomic_sources)
    report["dependency_pins"] = dependency_pins(atomic)
    report["loom_source_sha256"] = source_digest()
    report["runner_sha256"] = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
    report["qualification_sha256"] = digest(ROOT, ["scripts/qualification/atomic_shadow_host.exs", "scripts/qualification/atomic_accounting_recovery.exs", "scripts/qualification/atomic_cohort_recovery.exs", "scripts/qualification/atomic_acceptance_recovery.exs"])
    report["atomic_base_revision"] = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=atomic, text=True).strip()
    report["loom_base_revision"] = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    env = dict(os.environ, ERL_FLAGS="+S 4:4", MIX_ENV="test", HEX_OFFLINE="1",
               ATOMIC_LOOM_CLIENT_PATH=str(ROOT / "packages/loom_client"),
               ATOMIC_LOOM_AIRLOCK_PATH=str(ROOT / "packages/loom_airlock"),
               ATOMIC_TEST_PGPORT=str(pgport), ATOMIC_TEST_HTTPPORT=str(free_port()),
               LOOM_S7_QUALIFICATION="1", LOOM_S7_URL=f"http://127.0.0.1:{port}",
               LOOM_S7_RECEIVER_KEY=secrets.token_hex(32),
               LOOM_S7_APP_TOKEN=tokens[0], LOOM_S7_WORKER_TOKEN=tokens[1], LOOM_S7_OTHER_TOKEN=tokens[2],
               LOOM_S7_PORT=str(port), LOOM_S7_PGPORT=str(pgport), LOOM_S7_READY=str(output / "ready"),
               LOOM_CANCELLATION_REPORT=str(output / "cancellation.json"),
               LOOM_S7_CREDENTIALS=str(output / "credentials.json"), LOOM_S7_REPORT=str(output / "shadow.json"),
               ATOMIC_LOOM_CATALOGUE=str(atomic / "apps/atomic/lib/atomic/orchestration/loom/catalogue.ex"))
    if args.parity_input:
        env["LOOM_PARITY_INPUT"] = str(args.parity_input.resolve())
        env["LOOM_PARITY_OUTPUT"] = str(output / "parity-observations.json")
    else:
        env.pop("LOOM_PARITY_INPUT", None)
        env.pop("LOOM_PARITY_OUTPUT", None)
    for key in ["MIX_BUILD_PATH", "MIX_DEPS_PATH", "MIX_EXS", "MIX_TEST_PARTITION"]:
        env.pop(key, None)
    if not args.local_client:
        env.pop("ATOMIC_LOOM_CLIENT_PATH", None)
        env.pop("ATOMIC_LOOM_AIRLOCK_PATH", None)
    credentials = []
    for i, token in enumerate(tokens):
        credentials.append({"token_sha256": hashlib.sha256(token.encode()).hexdigest(),
            "scope": {"application": "atomic", "tenant": "11111111-1111-4111-8111-111111111111" if i < 2 else "other", "resource": "runs"},
            "actor": {"id": "worker" if i == 1 else "application", "authority_ref": "shadow-v1"},
            "roles": ["worker"] if i == 1 else ["application"],
            "workflows": [[name, version] for name in ["atomic.generation", "atomic.publication", "atomic.rollback", "atomic.restore"] for version in ["1", "2"]]})
    credential_file = output / "credentials.json"
    credential_file.write_text(json.dumps({"version": 1, "credentials": credentials}))
    credential_file.chmod(0o600)
    host = None
    container_started = False

    def save():
        (output / "report.json").write_text(json.dumps(report, indent=2) + "\n")

    def run(label, command, cwd=ROOT, timeout=300):
        print("START", label, flush=True)
        result = subprocess.run(command, cwd=cwd, env=env, capture_output=True, text=True, timeout=timeout)
        log = result.stdout + result.stderr
        for token in tokens:
            log = log.replace(token, "[REDACTED]")
        (output / (label + ".log")).write_text(log)
        report["steps"].append({"name": label, "passed": result.returncode == 0})
        save()
        if result.returncode:
            raise RuntimeError(f"{label} failed; see {output / (label + '.log')}")
        print("PASS", label, flush=True)

    def interrupted(signum, _frame):
        raise KeyboardInterrupt(f"Interrupted by signal {signum}")

    def start_host():
        nonlocal host
        (output / "ready").unlink(missing_ok=True)
        with open(output / "service.log", "a") as log:
            host = subprocess.Popen(["mix", "run", str(ROOT / "scripts/qualification/atomic_shadow_host.exs")],
                cwd=ROOT / "packages/loom_server", env=env, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        deadline = time.monotonic() + 60
        while not (output / "ready").exists():
            if host.poll() is not None or time.monotonic() >= deadline:
                raise RuntimeError("service did not start; see service.log")
            time.sleep(.1)

    def stop_host():
        if host and host.poll() is None:
            os.killpg(host.pid, signal.SIGTERM)
            try:
                host.wait(timeout=15)
            except subprocess.TimeoutExpired:
                os.killpg(host.pid, signal.SIGKILL)
                host.wait(timeout=5)

    previous_handler = signal.signal(signal.SIGTERM, interrupted)
    try:
        run("database", ["docker", "run", "--detach", "--rm", "--name", name, "--publish",
            f"127.0.0.1:{pgport}:5432", "--env", "POSTGRES_PASSWORD=postgres", "--tmpfs", "/var/lib/postgresql",
            "postgres:18.6@sha256:86c951e05bf56c93d95d397747fb8820ac76cc3bedb78f43abd83eedbe3666ae"])
        container_started = True
        deadline = time.monotonic() + 30
        while subprocess.run(["docker", "exec", name, "pg_isready", "-h", "127.0.0.1", "-U", "postgres"],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
            if time.monotonic() >= deadline:
                raise RuntimeError("database did not start")
            time.sleep(.1)
        run("engine-database", ["docker", "exec", name, "psql", "-U", "postgres", "-v", "ON_ERROR_STOP=1",
            "-c", "CREATE DATABASE loom_s7"])
        run("atomic-drop-empty", ["mix", "ecto.drop", "-r", "Atomic.Repo"], atomic)
        run("atomic-create", ["mix", "ecto.create", "-r", "Atomic.Repo"], atomic)
        run("atomic-fresh-migrate", ["mix", "ecto.migrate", "-r", "Atomic.Repo"], atomic)
        start_host()
        if args.parity_only:
            run("atomic-parity", ["mix", "test", "apps/atomic/test/atomic/orchestration/loom/parity_service_test.exs"], atomic, timeout=900)
        elif args.cancellation:
            run("atomic-cancellation", ["mix", "test",
                "apps/atomic/test/atomic/orchestration/loom/cancellation_service_test.exs",
                "apps/atomic/test/atomic/orchestration/loom/worker_recovery_test.exs",
                "apps/atomic/test/atomic/orchestration/loom/integration_test.exs",
                "apps/atomic/test/atomic/orchestration/loom/operations_test.exs"], atomic)
        else:
            run("atomic-contracts", ["mix", "test", "apps/atomic/test/atomic/orchestration/loom",
                "apps/atomic/test/atomic/versions_test.exs", "apps/atomic/test/atomic/deployment_rollback_test.exs",
                "apps/atomic/test/atomic/preview/borrowed_session_test.exs",
                "apps/atomic/test/atomic/local_cache_test.exs",
                "apps/atomic/test/atomic/generation/operation_boundary_test.exs",
                "apps/atomic/test/atomic_billing/reservations_test.exs",
                "apps/atomic_workspace_controller/test/atomic_workspace_controller/app_runtime_test.exs"], atomic)
        if args.precommit:
            # Some browser suite cases intentionally exercise the documented test port.
            env["ATOMIC_TEST_HTTPPORT"] = "4002"
            run("atomic-precommit", ["mix", "precommit"], atomic, timeout=1200)
            run("atomic-boundaries", ["mix", "atomic.boundaries"], atomic)
        if args.recovery:
            fixture = str(ROOT / "scripts/qualification/atomic_accounting_recovery.exs")
            state = str(output / "accounting-state.json")
            run("accounting-seed", ["mix", "run", fixture, "seed", state], atomic)
            stop_host()
            run("accounting-resolve-during-outage", ["mix", "run", fixture, "resolve", state], atomic)
            start_host()
            run("accounting-settle-after-restart", ["mix", "run", fixture, "settle", state], atomic)
            run("accounting-verify-fresh-vm", ["mix", "run", fixture, "verify", state], atomic)
            report["accounting_recovery"] = {"result": "passed", "atomic_vms": 4, "loom_restart": True, "receipt_provenance": "synthetic"}
        if args.cohort:
            fixture = str(ROOT / "scripts/qualification/atomic_restore_recovery.exs")
            state = str(output / "restore-state.json")
            for phase in ("seed", "verify"):
                run("restore-" + phase, ["mix", "run", fixture, phase, state], atomic)
            report["restore_recovery"] = {"result": "passed", "atomic_vms": 2,
                "committed_receipt_recovered": True, "local_caches_removed": True,
                "duplicate_checkpoints": 0, "provider_stop_evidence": "not_claimed"}
            fixture = str(ROOT / "scripts/qualification/atomic_cohort_recovery.exs")
            state = str(output / "cohort-state.json")
            for phase in ("seed", "rollback", "verify"):
                run("cohort-" + phase, ["mix", "run", fixture, phase, state], atomic)
            report["cohort_recovery"] = {"result": "passed", "atomic_vms": 3,
                "generation_publication_owners_retained": True, "rollback_restore_owners_retained": True, "restore_fences_retained": True,
                "rollback_only_new_routing": True, "drain_correctly_blocked": True}
        if args.acceptance:
            fixture = str(ROOT / "scripts/qualification/atomic_acceptance_recovery.exs")
            state = str(output / "acceptance-state.json")
            for phase in ("seed", "race", "revoke", "verify"):
                run("acceptance-" + phase, ["mix", "run", fixture, phase, state], atomic)
            report["acceptance_recovery"] = {"result": "passed", "atomic_vms": 4,
                                             "evidence_provenance": "synthetic", "production_activated": False}

        cancellation = output / "cancellation.json"
        if cancellation.exists():
            report["cancellation_sha256"] = hashlib.sha256(cancellation.read_bytes()).hexdigest()
        if digest(atomic, atomic_sources) != report["atomic_source_sha256"] or source_digest() != report["loom_source_sha256"]:
            raise RuntimeError("Atomic integration source changed during qualification")
        report["result"] = "passed"
    except (Exception, KeyboardInterrupt) as error:
        report.update(result="failed", error=str(error))
    finally:
        stop_host()
        if container_started:
            result = subprocess.run(["docker", "rm", "--force", name], capture_output=True)
            report["cleanup"] = "passed" if result.returncode == 0 else "failed"
            if result.returncode:
                report["result"] = "failed"
        credential_file.unlink(missing_ok=True)
        (output / "ready").unlink(missing_ok=True)
        save()
        signal.signal(signal.SIGTERM, previous_handler)
    print(report["result"].upper() + ": " + str(output / "report.json"), flush=True)
    return 0 if report["result"] == "passed" else 1


if __name__ == "__main__":
    raise SystemExit(main())
