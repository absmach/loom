#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Run focused HTTP/client tests on an owned disposable PostgreSQL Compose project."""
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

from check_d3_release import source_digest
from airlock_candidate import candidate as airlock_candidate

ROOT = Path(__file__).resolve().parents[1]
PACKAGE = ROOT / "packages/loom_server"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--service-host-only", action="store_true", help="Diagnostic cold-process run; omits HTTP test-suite qualification")
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    airlock = airlock_candidate()
    acceptance = ROOT / "docs/internal/qualification/s4/cross_application_test.exs"
    acceptance_sha = hashlib.sha256(acceptance.read_bytes()).hexdigest()
    project = "loom-server-test-" + secrets.token_hex(6)
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    admin, runtime = secrets.token_hex(24), secrets.token_hex(24)
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("LOOM_", "COMPOSE_", "RELEASE_")) and k not in {
               "MIX_ENV", "MIX_BUILD_PATH", "MIX_DEPS_PATH", "MIX_EXS", "ERL_LIBS", "DEBUG"}}
    env.update(LOOM_SERVER_PG_TEST="1", LOOM_PG_PORT=str(port),
               LOOM_AIRLOCK_PATH=airlock["path"], LOOM_PG_TEST_PORT=str(port), LOOM_PG_MIGRATOR_PASSWORD=admin,
               LOOM_PG_RUNTIME_PASSWORD=runtime, LOOM_PG_TEST_MIGRATOR_PASSWORD=admin,
               LOOM_PG_TEST_RUNTIME_PASSWORD=runtime, MIX_ENV="test")
    compose = ["docker", "compose", "-p", project, "-f", str(ROOT / "examples/postgres/compose.yaml")]
    report = {"result": "running", "profile": "cold-service diagnostic" if args.service_host_only else "application HTTP API on PostgreSQL",
              "revision": subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip(),
              "source_sha256": source_digest(), "airlock": airlock, "acceptance_sha256": acceptance_sha, "steps": [], "cleanup": "pending"}

    def write():
        (output / "report.json").write_text(json.dumps(report, indent=2) + "\n")

    def run(name, command, cwd=ROOT, timeout=180):
        print("START", name, flush=True)
        started = time.monotonic()
        result = subprocess.run(command, cwd=cwd, env=env, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, timeout=timeout)
        (output / (name + ".log")).write_text(result.stdout.replace(admin, "[REDACTED]").replace(runtime, "[REDACTED]"))
        passed = result.returncode == 0
        report["steps"].append({"name": name, "result": "passed" if passed else "failed",
                                "seconds": round(time.monotonic() - started, 2)})
        write()
        if not passed:
            raise RuntimeError(f"{name} failed; see {output / (name + '.log')}")
        print("PASS", name, flush=True)

    def interrupted(signum, _frame):
        raise KeyboardInterrupt(f"Interrupted by signal {signum}")

    previous = signal.signal(signal.SIGTERM, interrupted)
    write()
    try:
        run("database", compose + ["up", "-d", "--wait"])
        run("create-database", compose + ["exec", "-T", "postgres", "psql", "-U", "loom_migrator",
            "-d", "loom_pg1", "-v", "ON_ERROR_STOP=1", "-c", "CREATE DATABASE loom_pg_server"])
        run("worker-schema-upgrade", ["mix", "run", "scripts/qualify_worker_upgrade.exs"], PACKAGE)
        run("schema", ["mix", "run", "scripts/prepare_test_database.exs"], PACKAGE)
        if not args.service_host_only:
            for phase in ["seed", "recover", "release"]:
                run("pool-cold-" + phase, ["mix", "run", "scripts/qualify_pool_restart.exs", phase, str(output / "pool-cold-state.json")], PACKAGE)
            run("http-tests", ["mix", "test"], PACKAGE, timeout=300)
            run("airlock-integration", ["mix", "test", str(acceptance)], ROOT / "packages/loom_airlock")
        run("service-host", ["python3", "scripts/check_service_host.py", "--output", str(output / "service-host")], timeout=300)
        if source_digest() != report["source_sha256"] or airlock_candidate() != airlock or hashlib.sha256(acceptance.read_bytes()).hexdigest() != acceptance_sha:
            raise RuntimeError("Source changed during the run; evidence is not for one candidate")
        report["result"] = "passed"
    except (Exception, KeyboardInterrupt) as error:
        report["result"] = "failed"
        report["error"] = str(error).replace(admin, "[REDACTED]").replace(runtime, "[REDACTED]")
    finally:
        try:
            run("cleanup", compose + ["down", "--volumes", "--remove-orphans"])
            report["cleanup"] = "passed"
        except (Exception, KeyboardInterrupt) as error:
            report["cleanup"] = "failed"
            report["result"] = "failed"
            report["cleanup_error"] = str(error)
        write()
        signal.signal(signal.SIGTERM, previous)
    print(f"{report['result'].upper()}: {output / 'report.json'}", flush=True)
    raise SystemExit(0 if report["result"] == "passed" else 1)


if __name__ == "__main__":
    main()
