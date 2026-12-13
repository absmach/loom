#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Run the Python, JavaScript and Go SDK tests against a disposable Loom service.

Starts packages/loom_server/scripts/python_worker_host.exs (MIX_ENV=test, ETS storage),
waits for its LOOM_READY line, starts a dev server (``mix loom.serve``, virtual clock)
on scripts/fixtures/test_kit for the test kit tests (LOOM_DEV_URL), runs the Python SDK's unit and integration tests and,
when Node is installed, the JavaScript SDK's, and when Go is installed, the Go SDK's unit
and integration tests, all with LOOM_URL set, and always
stops the host. Exit status is non-zero if any suite fails.

The AI adapter tests run only when their libraries are given: LOOM_AI_SDK_DIR (an npm
prefix with ``ai`` 7 and ``@ai-sdk/mcp``) and LOOM_OPENAI_AGENTS_DIR (a ``pip install
--target`` directory with ``openai-agents`` and ``cryptography``). With --require-adapters, a missing library,
Node or Go fails the run instead of skipping its tests; scripts/release/prepare.py
installs the libraries.
"""

import argparse
import importlib.util
import os
import pathlib
import secrets
import socket
import shutil
import subprocess
import sys
import tempfile
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
SERVER = ROOT / "packages" / "loom_server"
SDK = ROOT / "packages" / "loom_python"
JS = ROOT / "packages" / "loom_js"
GO = ROOT / "packages" / "loom_go"
KIT = ROOT / "scripts" / "fixtures" / "test_kit"


def missing_adapters() -> list:
    """What --require-adapters needs and this machine lacks."""
    missing = [tool for tool in ("node", "go") if not shutil.which(tool)]
    ai = pathlib.Path(os.environ.get("LOOM_AI_SDK_DIR") or "/nonexistent") / "node_modules"
    missing += [f"{package} in LOOM_AI_SDK_DIR" for package in ("ai", "@ai-sdk/mcp")
                if not (ai / package / "package.json").is_file()]
    agents = pathlib.Path(os.environ.get("LOOM_OPENAI_AGENTS_DIR") or "/nonexistent") / "agents"
    if not (agents / "__init__.py").is_file():
        missing.append("openai-agents in LOOM_OPENAI_AGENTS_DIR")
    # The encryption codec tests: cryptography from there or from this Python.
    if not (agents.parent / "cryptography" / "__init__.py").is_file() and not importlib.util.find_spec("cryptography"):
        missing.append("cryptography in LOOM_OPENAI_AGENTS_DIR")
    return missing


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--require-adapters", action="store_true",
                        help="fail, instead of skipping, when an AI adapter library, Node or Go is missing")
    args = parser.parse_args()
    if args.require_adapters and (missing := missing_adapters()):
        sys.stderr.write("Missing for --require-adapters: " + ", ".join(missing) +
                         "\nInstall the libraries with scripts/release/prepare.py and export what it prints.\n")
        return 2
    # Free ports for the JavaScript and Python push endpoints, which the host
    # invokes, and the dev server: held open together, so they are distinct.
    probes = [socket.socket() for _ in range(3)]
    for probe in probes:
        probe.bind(("127.0.0.1", 0))
    ports = [probe.getsockname()[1] for probe in probes]
    for probe in probes:
        probe.close()
    # Both servers' output, kept for diagnosing failures.
    logs = tempfile.mkdtemp(prefix="loom-sdk-check-")
    push = {"LOOM_PUSH_PORT": str(ports[0]), "LOOM_PUSH_PY_PORT": str(ports[1]),
            "LOOM_PUSH_SECRET": secrets.token_hex(24)}
    env = {**os.environ, "MIX_ENV": "test", **push}
    host = subprocess.Popen(["mix", "run", "--no-halt", "scripts/python_worker_host.exs"], cwd=SERVER, env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    dev = subprocess.Popen(["mix", "loom.serve", "--workflows", str(KIT), "--port", str(ports[2])], cwd=SERVER,
                           env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    port = None
    lines = []
    deadline = time.time() + 600
    try:
        while time.time() < deadline:
            line = host.stdout.readline()
            if not line:
                break
            lines.append(line)
            if line.startswith("LOOM_READY "):
                port = int(line.split()[1])
                break
        if port is None:
            sys.stderr.write("Loom host did not start:\n" + "".join(lines[-40:]))
            return 2
        # Keep draining host output so it never blocks on a full pipe.
        threading.Thread(target=keep, args=(host.stdout, os.path.join(logs, "host.log"), lines), daemon=True).start()
        dev_lines = []
        while time.time() < deadline:
            line = dev.stdout.readline()
            if not line or line.startswith("Loom dev server at"):
                break
            dev_lines.append(line)
        if dev.poll() is not None:
            sys.stderr.write("Loom dev server did not start:\n" + "".join(dev_lines[-40:]))
            return 2
        threading.Thread(target=keep, args=(dev.stdout, os.path.join(logs, "dev.log"), dev_lines), daemon=True).start()
        test_env = {**os.environ, "LOOM_URL": f"http://127.0.0.1:{port}", **push,
                    "LOOM_DEV_URL": f"http://127.0.0.1:{ports[2]}"}
        # LOOM_OPENAI_AGENTS_DIR: a `pip install --target` directory with openai-agents and
        # cryptography, for the adapter and encryption tests (skipped without them).
        agents_dir = os.environ.get("LOOM_OPENAI_AGENTS_DIR")
        python_env = {**test_env, "PYTHONPATH": os.pathsep.join(
            p for p in [str(SDK / "src"), agents_dir, test_env.get("PYTHONPATH")] if p)}
        python = subprocess.run([sys.executable, "-m", "unittest", "discover", "-s", "tests", "-v"], cwd=SDK,
                                env=python_env)
        status = python.returncode
        if shutil.which("node"):
            # One file at a time: the worker tests claim every queued research attempt.
            files = sorted(str(p.relative_to(JS)) for p in (JS / "test").glob("*.test.js"))
            javascript = subprocess.run(["node", "--test", "--test-concurrency=1", *files], cwd=JS, env=test_env)
            status = status or javascript.returncode
        else:
            print("node not found: skipping the JavaScript SDK tests")
        if shutil.which("go"):
            # One build job and two threads keep the compile's memory bounded.
            go_env = {**test_env, "GOFLAGS": "-p=1", "GOMAXPROCS": "2", "GOMEMLIMIT": "400MiB"}
            golang = subprocess.run(["go", "test", "-count=1", "./..."], cwd=GO, env=go_env)
            status = status or golang.returncode
        else:
            print("go not found: skipping the Go SDK tests")
        if status:
            sys.stderr.write(f"\nServer logs: {logs}\n--- host.log (last 60 lines) ---\n")
            with open(os.path.join(logs, "host.log")) as log:
                sys.stderr.write("".join(log.readlines()[-60:]))
        return status
    finally:
        for process in (host, dev):
            process.terminate()
            try:
                process.wait(timeout=20)
            except subprocess.TimeoutExpired:
                process.kill()


def keep(stream, path, earlier):
    """Write a server's output to path, with a timestamp per line, until it ends."""
    with open(path, "w") as log:
        log.writelines(earlier)
        for line in stream:
            log.write(time.strftime("%H:%M:%S ") + line)
            log.flush()


if __name__ == "__main__":
    sys.exit(main())
