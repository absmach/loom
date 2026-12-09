#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Build a pinned Git dashboard consumer and serve its release without asset sources.

Uses normal Hex dependencies (network/cache) and a temporary local Git snapshot.
No user-repository commits, Node, Tailwind rebuilds, or paid agents are involved.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import tempfile
import time
import urllib.error
import urllib.request

from check_embedded_package import ROOT, capture, run


def get(url):
    with urllib.request.urlopen(url, timeout=2) as response:
        return response.read().decode()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--postgres', action='store_true', default=True)
    args = parser.parse_args()
    if args.postgres:
        assert os.environ.get('LOOM_PG_DASHBOARD_TEST') == '1', 'Use check_postgres_dashboard.py'
        assert os.environ.get('LOOM_PG_DATABASE') == 'loom_pg4_dashboard_package'
    with tempfile.TemporaryDirectory(prefix="loom-dashboard-package-") as temporary:
        scratch = Path(temporary)
        source = scratch / "source"
        source.mkdir()
        roots = ["apps/loom_store", "apps/loom_core", "apps/loom_trace", "packages/loom_client", "packages/loom_elixir",
                 "packages/loom_dashboard", "packages/loom_server", "examples/authoring_worker",
                 "examples/dashboard_host", "rebar.config"]
        paths = subprocess.check_output(
            ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", *roots], cwd=ROOT
        ).split(b"\0")
        for raw in paths:
            if not raw:
                continue
            relative = Path(os.fsdecode(raw))
            original = ROOT / relative
            if original.is_file():
                target = source / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(original, target)
        run(["git", "init", "-q"], source)
        run(["git", "add", "."], source)
        run(["git", "-c", "user.name=Loom dashboard fixture", "-c", "user.email=fixture@localhost",
             "-c", "commit.gpgsign=false", "commit", "-qm", "Dashboard qualification snapshot"], source)
        revision = capture(["git", "rev-parse", "HEAD"], source)
        consumer = scratch / "consumer"
        shutil.copytree(source / "examples/dashboard_host", consumer)
        project = consumer / "mix.exs"
        dependency = f'{{:loom_dashboard, git: {json.dumps(source.as_uri())}, ref: "{revision}", subdir: "packages/loom_dashboard"}}'
        project.write_text(project.read_text().replace(
            '{:loom_dashboard, path: Path.expand("../../packages/loom_dashboard", __DIR__)}', dependency).replace(
            '{:loom_server, path: Path.expand("../../packages/loom_server", __DIR__)}',
            '{:loom_server, path: Path.expand("deps/loom_dashboard/packages/loom_server", __DIR__)}').replace(
            '{:authoring_worker, path: "../authoring_worker"}',
            '{:authoring_worker, path: Path.expand("deps/loom_dashboard/examples/authoring_worker", __DIR__)}'))
        assert dependency in project.read_text(), "example dependency format changed"
        env = dict(os.environ, MIX_ENV="prod")
        for key in ["ERL_LIBS", "ERL_FLAGS", "ELIXIR_ERL_OPTIONS", "MIX_BUILD_PATH", "MIX_DEPS_PATH", "MIX_EXS"]:
            env.pop(key, None)
        run(["mix", "deps.get"], consumer, env)
        assert revision in (consumer / "mix.lock").read_text()
        shutil.rmtree(source)
        # Prove compilation and release serving use the package's committed assets.
        shutil.rmtree(consumer / "assets")
        for asset_source in (consumer / "deps/loom_dashboard").rglob("assets"):
            if asset_source.is_dir() and "priv" not in asset_source.parts:
                shutil.rmtree(asset_source)
        run(["mix", "compile", "--warnings-as-errors"], consumer, env)
        run(["mix", "release"], consumer, env)
        release = consumer / "_build/prod/rel/dashboard_host"
        libraries = {p.name.rsplit("-", 1)[0] for p in (release / "lib").iterdir()}
        assert {"loom_store", "loom_core", "loom_trace", "loom_elixir", "loom_dashboard",
                "loom_server", "authoring_worker", "epgsql", "pooler"} <= libraries
        assert not ({"mnesia", "loom", "loom_code", "loom_runtime", "loom_adapters", "loom_cli", "loom_tui"} & libraries)
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            port = listener.getsockname()[1]
        boot = dict(env, RELEASE_DISTRIBUTION="none", PHX_SERVER="true", PORT=str(port),
                    LOOM_MNESIA_DIR=str(scratch / "mnesia"),
                    LOOM_STORAGE="postgres", LOOM_DEMO_SEED="true")
        executable = str(release / "bin/dashboard_host")
        command = [executable, "start"]
        if args.postgres:
            boot['LOOM_STORAGE'] = 'postgres'
            # Eval in the packaged VM; assert the real backend before serving HTTP.
            boot_script = (
                '{:ok, _} = Application.ensure_all_started(:dashboard_host); '
                '{:postgres, _} = DashboardHost.Storage.backend(); '
                '%{store: {:loom_store_pg, _}} = :loom_instance.dependencies(DashboardHost.Loom); '
                '{:error, :bad_name} = :code.lib_dir(:mnesia); :non_existing = :code.which(:mnesia); '
                'for m <- [:loom_store_mnesia, :loom_import, :loom_effects_mnesia, :loom_outbox_mnesia], do: (:non_existing = :code.which(m)); '
                'IO.puts("SQL_PACKAGE_READY"); Process.sleep(:infinity)')
            command = [executable, 'eval', boot_script]
        with (scratch / "release.log").open("w+") as log:
            process = subprocess.Popen(command,
                                       cwd=consumer, env=boot, stdout=log, stderr=subprocess.STDOUT,
                                       start_new_session=True)
            try:
                base = f"http://127.0.0.1:{port}"
                deadline = time.monotonic() + 30
                while True:
                    try:
                        html = get(base + "/loom")
                        backend_ready = not args.postgres or 'SQL_PACKAGE_READY' in (scratch / 'release.log').read_text()
                        if "Product brief" in html and backend_ready:
                            break
                    except (OSError, urllib.error.URLError):
                        pass
                    if process.poll() is not None or time.monotonic() > deadline:
                        log.seek(0)
                        raise RuntimeError("Dashboard release did not become ready:\n" + log.read())
                    time.sleep(0.1)
                if args.postgres:
                    log.flush()
                    assert 'SQL_PACKAGE_READY' in (scratch / 'release.log').read_text()
                    assert not (scratch / 'mnesia').exists()
                    assert not list(consumer.rglob('Mnesia*'))
                assert "loom-dashboard" in html
                assert ".loom-dashboard" in get(base + "/loom-assets/v1/dashboard.css")
                hooks = get(base + "/loom-assets/v1/hooks.js")
                host_js = get(base + "/assets/app.js")
                for hook in ("LoomGraph", "LoomActivity", "LoomRun", "LoomRuns"):
                    assert "export const " + hook in hooks
                    assert hook in host_js
                print(json.dumps({"result": "passed", "snapshot": revision,
                                  "consumer": "git-pinned", "release": "PostgreSQL, Mnesia absent" + " + packaged CSS/hooks/host JS",
                                  "asset_sources": "removed before build", "coding_applications": []}), flush=True)
            finally:
                if process.poll() is None:
                    os.killpg(process.pid, signal.SIGTERM)
                    try:
                        process.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        os.killpg(process.pid, signal.SIGKILL)
                        process.wait()


if __name__ == "__main__":
    main()
