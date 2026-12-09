#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""S6 operational lifecycle and service release qualification on owned disposable databases."""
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

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from check_d3_release import source_digest
from airlock_candidate import candidate


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--diagnostic", action="store_true", help="Allow source edits; result is diagnostic only")
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    fixture = ROOT / "packages/loom_server/scripts/qualify_active_restore.exs"
    fixture_hash = hashlib.sha256(fixture.read_bytes()).hexdigest()
    companion = candidate()
    project = "loom-s6-release-" + secrets.token_hex(6)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    admin, runtime = secrets.token_hex(24), secrets.token_hex(24)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("LOOM_", "COMPOSE_", "RELEASE_")) and k not in {"MIX_ENV", "MIX_BUILD_PATH", "MIX_DEPS_PATH", "MIX_EXS", "ERL_LIBS", "DEBUG"}}
    env.update(LOOM_S6_PG_TEST="1", LOOM_SERVER_PG_TEST="1", LOOM_PG_PORT=str(port), LOOM_PG_TEST_PORT=str(port),
               LOOM_PG_MIGRATOR_PASSWORD=admin, LOOM_PG_RUNTIME_PASSWORD=runtime,
               LOOM_PG_TEST_MIGRATOR_PASSWORD=admin, LOOM_PG_TEST_RUNTIME_PASSWORD=runtime,
               LOOM_AIRLOCK_PATH=companion["path"], MIX_ENV="test")
    compose = ["docker", "compose", "-p", project, "-f", str(ROOT / "examples/postgres/compose.yaml")]
    report = {"result": "running", "profile": "diagnostic" if args.diagnostic else "S6 operational lifecycle and single-owner release",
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
        run("authority-database", compose + ["exec", "-T", "postgres", "psql", "-U", "loom_migrator", "-d", "loom_pg1", "-v", "ON_ERROR_STOP=1", "-c", "CREATE DATABASE loom_s5_authority"])
        run("authority-schema", ["mix", "run", "scripts/prepare_lifecycle_authority.exs"], ROOT / "packages/loom_server")
        run("lifecycle-http", ["mix", "test", "test/service_lifecycle_test.exs", "test/lifecycle_test.exs", "test/contract_test.exs"], ROOT / "packages/loom_server")
        run("restore-seed", ["mix", "run", str(fixture), "seed", str(output)], ROOT / "packages/loom_server")
        dump = subprocess.run(compose + ["exec", "-T", "postgres", "pg_dump", "-U", "loom_migrator", "-d", "loom_pg_server", "-Fc"], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60, check=True)
        checkpoint = output / "checkpoint.dump"
        checkpoint.write_bytes(dump.stdout)
        report["checkpoint_sha256"] = hashlib.sha256(dump.stdout).hexdigest()
        run("restore-advance", ["mix", "run", str(fixture), "advance", str(output)], ROOT / "packages/loom_server")
        run("drop-owned-engine", compose + ["exec", "-T", "postgres", "psql", "-U", "loom_migrator", "-d", "loom_pg1", "-v", "ON_ERROR_STOP=1", "-c", "DROP DATABASE loom_pg_server WITH (FORCE)"])
        run("recreate-owned-engine", compose + ["exec", "-T", "postgres", "psql", "-U", "loom_migrator", "-d", "loom_pg1", "-v", "ON_ERROR_STOP=1", "-c", "CREATE DATABASE loom_pg_server"])
        restored = subprocess.run(compose + ["exec", "-T", "postgres", "pg_restore", "-U", "loom_migrator", "-d", "loom_pg_server", "--exit-on-error"], env=env, input=dump.stdout, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60, check=True)
        report["database_restore"] = "pg_dump archive restored into recreated engine database; authority untouched"
        run("restore-reconcile", ["mix", "run", str(fixture), "reconcile", str(output)], ROOT / "packages/loom_server")
        run("restore-reopen", ["mix", "run", str(fixture), "reopen", str(output)], ROOT / "packages/loom_server")
        report["recovery"] = json.loads((output / "restore-result.json").read_text())
        run("load-soak", ["mix", "run", "scripts/qualify_service_load.exs", str(output)], ROOT / "packages/loom_server", timeout=300)
        report["load"] = json.loads((output / "load-result.json").read_text())
        if not args.diagnostic and (source_digest() != report["source_sha256"] or candidate() != companion or hashlib.sha256(fixture.read_bytes()).hexdigest() != fixture_hash):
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
