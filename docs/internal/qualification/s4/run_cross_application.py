#!/usr/bin/env python3
"""Retained S4 acceptance runner. Owns and removes its disposable PostgreSQL DB."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import secrets
import signal
import socket
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / "scripts"))
from check_d3_release import source_digest
from airlock_candidate import candidate


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    fixture = Path(__file__).with_name("cross_application_test.exs")
    fixture_hash = hashlib.sha256(fixture.read_bytes()).hexdigest()
    companion = candidate()
    project = "loom-s4-cross-" + secrets.token_hex(6)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    admin, runtime = secrets.token_hex(24), secrets.token_hex(24)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("LOOM_", "COMPOSE_", "RELEASE_")) and k not in {"MIX_ENV", "MIX_BUILD_PATH", "MIX_DEPS_PATH", "MIX_EXS", "ERL_LIBS", "DEBUG"}}
    env.update(LOOM_SERVER_PG_TEST="1", LOOM_PG_PORT=str(port), LOOM_PG_TEST_PORT=str(port),
               LOOM_PG_MIGRATOR_PASSWORD=admin, LOOM_PG_RUNTIME_PASSWORD=runtime,
               LOOM_PG_TEST_MIGRATOR_PASSWORD=admin, LOOM_PG_TEST_RUNTIME_PASSWORD=runtime,
               LOOM_AIRLOCK_PATH=companion["path"], MIX_ENV="test")
    compose = ["docker", "compose", "-p", project, "-f", str(ROOT / "examples/postgres/compose.yaml")]
    report = {"result": "running", "profile": "two applications, weighted Airlock execution and recovery",
              "source_sha256": source_digest(), "airlock": companion, "fixture_sha256": fixture_hash,
              "runner_sha256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
              "steps": [], "cleanup": "pending"}

    def write():
        (output / "report.json").write_text(json.dumps(report, indent=2) + "\n")

    def run(name, command, cwd=ROOT, timeout=180):
        print("START", name, flush=True)
        started = time.monotonic()
        completed = subprocess.run(command, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=timeout)
        (output / (name + ".log")).write_text(completed.stdout.replace(admin, "[REDACTED]").replace(runtime, "[REDACTED]"))
        report["steps"].append({"name": name, "result": "passed" if completed.returncode == 0 else "failed", "seconds": round(time.monotonic() - started, 2)})
        write()
        if completed.returncode:
            raise RuntimeError(name + " failed")
        print("PASS", name, flush=True)

    def interrupted(signum, _):
        raise KeyboardInterrupt(str(signum))

    previous = signal.signal(signal.SIGTERM, interrupted)
    write()
    try:
        run("database", compose + ["up", "-d", "--wait"])
        run("create-database", compose + ["exec", "-T", "postgres", "psql", "-U", "loom_migrator", "-d", "loom_pg1", "-v", "ON_ERROR_STOP=1", "-c", "CREATE DATABASE loom_pg_server"])
        run("schema", ["mix", "run", "scripts/prepare_test_database.exs"], ROOT / "packages/loom_server")
        run("cross-application", ["mix", "test", str(fixture)], ROOT / "packages/loom_airlock")
        if source_digest() != report["source_sha256"] or candidate() != companion or hashlib.sha256(fixture.read_bytes()).hexdigest() != fixture_hash:
            raise RuntimeError("candidate or acceptance artifact changed during qualification")
        report["result"] = "passed"
    except (Exception, KeyboardInterrupt) as error:
        report["result"] = "failed"
        report["error"] = str(error).replace(admin, "[REDACTED]").replace(runtime, "[REDACTED]")
    finally:
        try:
            run("cleanup", compose + ["down", "--volumes", "--remove-orphans"])
            report["cleanup"] = "passed"
        except (Exception, KeyboardInterrupt):
            report.update(result="failed", cleanup="failed")
        signal.signal(signal.SIGTERM, previous)
        write()
    print(report["result"].upper(), output / "report.json", flush=True)
    return 0 if report["result"] == "passed" else 1


if __name__ == "__main__":
    sys.exit(main())
