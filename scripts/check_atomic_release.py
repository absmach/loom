#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Build Atomic's coordinated release and probe it against an owned empty database.

Requires Docker BuildKit, the existing SSH agent and trusted GitHub host keys.
No image is pushed and no configured product database is contacted.
"""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import time

from check_atomic_shadow import ATOMIC_SOURCES, ROOT, digest, dependency_pins


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--atomic", type=Path, default=ROOT.parent / "atomic")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--known-hosts", type=Path, default=Path.home() / ".ssh/known_hosts")
    parser.add_argument("--buildx", type=Path, help="Optional standalone Docker Buildx executable")
    args = parser.parse_args()
    atomic, output = args.atomic.resolve(), args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    name = "atomic-s7c-" + secrets.token_hex(5)
    tag, network, pg = "atomic:" + name, name + "-network", name + "-pg"
    report = {"schema_version": 1, "result": "running", "steps": [], "cleanup": "pending",
              "atomic_source_sha256": digest(atomic, ATOMIC_SOURCES), "image_tag": tag,
              "dependency_pins": dependency_pins(atomic),
              "atomic_base_revision": subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=atomic, text=True).strip(),
              "dockerfile_sha256": hashlib.sha256((atomic / "Dockerfile").read_bytes()).hexdigest(),
              "lock_sha256": hashlib.sha256((atomic / "mix.lock").read_bytes()).hexdigest(),
              "production_cutover": False}
    network_created = False

    def save():
        (output / "report.json").write_text(json.dumps(report, indent=2) + "\n")

    def run(label, command, env=None, timeout=180):
        print("START", label, flush=True)
        with (output / (label + ".log")).open("w") as log:
            result = subprocess.run(command, cwd=atomic, env=env, stdout=log, stderr=subprocess.STDOUT, timeout=timeout)
        report["steps"].append({"name": label, "passed": result.returncode == 0})
        save()
        if result.returncode:
            raise RuntimeError(label + " failed; see retained log")
        print("PASS", label, flush=True)

    try:
        buildx = [str(args.buildx.resolve())] if args.buildx else ["docker", "buildx"]
        run("build", buildx + ["build", "--ssh", "default", "--secret",
            "id=github_known_hosts,src=" + str(args.known_hosts), "--load", "-t", tag, "."], timeout=1800)
        image = subprocess.check_output(["docker", "image", "inspect", "--format", "{{.Id}}", tag], text=True).strip()
        report["image_id"] = image
        run("nonroot-writable-state", ["docker", "run", "--rm", "--network", "none", "--entrypoint", "/bin/sh", image,
            "-ec", 'test "$(id -u)" != 0; test -w /app/state; touch /app/state/release-probe; rm /app/state/release-probe'])
        run("network", ["docker", "network", "create", network])
        network_created = True
        run("database", ["docker", "run", "-d", "--rm", "--name", pg, "--network", network,
            "-e", "POSTGRES_PASSWORD=postgres", "-e", "POSTGRES_DB=atomic_release", "--tmpfs", "/var/lib/postgresql",
            "postgres:18.6@sha256:86c951e05bf56c93d95d397747fb8820ac76cc3bedb78f43abd83eedbe3666ae"])
        deadline = time.monotonic() + 30
        while subprocess.run(["docker", "exec", pg, "pg_isready", "-U", "postgres"],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
            if time.monotonic() >= deadline:
                raise RuntimeError("database did not become ready")
            time.sleep(.2)
        values = {"DATABASE_URL": f"ecto://postgres:postgres@{pg}:5432/atomic_release",
            "SECRET_KEY_BASE": secrets.token_hex(64), "PLATFORM_ATOM_URL": "http://platform-unavailable.invalid",
            "PLATFORM_ATOM_ADMIN_ENTITY_ID": "11111111-1111-4111-8111-111111111111",
            "PLATFORM_ATOM_ADMIN_SECRET": secrets.token_hex(32), "PHX_HOST": "atomic.example.test",
            "PUBLISHED_APP_DOMAIN": "apps.example.net", "PREVIEW_APP_DOMAIN": "preview.example.org",
            "ATOMIC_CREDENTIAL_KEYS": "1:" + base64.b64encode(secrets.token_bytes(32)).decode(),
            "ERL_FLAGS": "+S 4:4", "ATOMIC_ROLE": "worker"}
        command = ["docker", "run", "--rm", "--name", name, "--network", network]
        for key in values:
            command += ["-e", key]
        env = dict(os.environ, **values)
        run("fresh-migrations", command + ["--entrypoint", "/app/bin/migrate", image], env)
        probe = '''
        for module <- [Atomic.Orchestration.Loom.Controls, Atomic.Orchestration.Loom.Drain,
          Atomic.Orchestration.Loom.Acceptance,
          Loom.Client, Loom.Airlock.Operation, Airlock.Runner.Kubernetes.Cleanup], do: Code.ensure_loaded!(module)
        nil = Atomic.Release.loom_cohort()
        {:ok, %{revision: 1, enabled: false}} = Atomic.Release.rollback_loom_cohort(0, "release-probe", "new routing disabled")
        {:error, :stale_revision} = Atomic.Release.rollback_loom_cohort(0, "release-probe", "stale rollback")
        {:error, :invalid_acceptance} = Atomic.Release.accept_loom_evidence("{}", "release-probe", "incomplete evidence")
        %{routing_open: false, legacy_retirement_ready: false} = Atomic.Release.loom_monitor()
        report = Atomic.Release.loom_drain(["11111111-1111-4111-8111-111111111111"])
        true = report.new_loom_routing_closed
        false = report.production_cutover
        IO.puts(Jason.encode!(report))
        '''
        run("release-controls", command + ["--entrypoint", "/app/bin/atomic", image, "eval", probe], env)
        if digest(atomic, ATOMIC_SOURCES) != report["atomic_source_sha256"]:
            raise RuntimeError("Atomic source changed during release qualification")
        report["result"] = "passed"
    except (Exception, KeyboardInterrupt) as error:
        report.update(result="failed", error=str(error))
    finally:
        subprocess.run(["docker", "rm", "-f", name, pg], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        clean = not network_created or subprocess.run(["docker", "network", "rm", network],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
        report["cleanup"] = "passed" if clean else "failed"
        if not clean:
            report["result"] = "failed"
        save()
    print(report["result"].upper() + ": " + str(output / "report.json"), flush=True)
    return 0 if report["result"] == "passed" else 1


if __name__ == "__main__":
    raise SystemExit(main())
