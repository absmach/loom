#!/usr/bin/env python3
"""Qualify path + commit-pinned Git SDK consumption without coding applications.

Creates an isolated local Git snapshot of the current engine/SDK sources, builds
fresh consumers, executes the shared fixture, and boots a durable release.
--postgres is called by check_postgres_embedded.py with disposable databases.
Pinned native dependencies use Hex cache/network. No user-repository commits or
paid services are required.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def run(args, cwd, env=None):
    print(f"[{cwd.name}] {' '.join(map(str, args))}", flush=True)
    return subprocess.run(args, cwd=cwd, env=env, check=True, text=True)


def capture(args, cwd):
    return subprocess.check_output(args, cwd=cwd).decode().strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--postgres', action='store_true')
    args = parser.parse_args()
    if args.postgres:
        assert os.environ.get('LOOM_PG_EMBEDDED_TEST') == '1', 'Use check_postgres_embedded.py'
    with tempfile.TemporaryDirectory(prefix="loom-package-") as temporary:
        scratch = Path(temporary)
        source = scratch / "source"
        source.mkdir()
        roots = ["apps/loom_store", "apps/loom_core", "packages/loom_elixir",
                 "examples/embedded_host", "rebar.config"]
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
        run(["git", "-c", "user.name=Loom packaging fixture", "-c", "user.email=fixture@localhost",
             "-c", "commit.gpgsign=false", "commit", "-qm", "Engine SDK qualification snapshot"], source)
        revision = capture(["git", "rev-parse", "HEAD"], source)
        sdk = source / "packages" / "loom_elixir"
        env = dict(os.environ, CC="/bin/false")
        # Never inherit another build's code paths, Mix project or build directory.
        for key in ["ERL_LIBS", "ERL_FLAGS", "ELIXIR_ERL_OPTIONS", "MIX_BUILD_PATH", "MIX_DEPS_PATH", "MIX_EXS"]:
            env.pop(key, None)

        for mode in ["path", "git"]:
            consumer = scratch / f"consumer-{mode}"
            shutil.copytree(source / "examples" / "embedded_host", consumer)
            dependency = (f'{{:loom_elixir, path: {json.dumps(str(sdk))}}}' if mode == "path" else
                          f'{{:loom_elixir, git: {json.dumps(source.as_uri())}, ref: "{revision}", subdir: "packages/loom_elixir"}}')
            project = consumer / "mix.exs"
            text = project.read_text().replace(
                '{:loom_elixir, path: Path.expand("../../packages/loom_elixir", __DIR__)}', dependency
            )
            assert dependency in text, "example dependency format changed"
            project.write_text(text)
            if args.postgres:
                env.update(LOOM_STORAGE="postgres", LOOM_PG_DATABASE="loom_pg4_embedded_" + mode)
            else:
                env['LOOM_STORAGE'] = 'mnesia'
            dev = dict(env, MIX_ENV="dev")
            run(["mix", "deps.get"], consumer, dev)
            run(["mix", "compile", "--warnings-as-errors", "--no-optional-deps"], consumer, dev)
            run(["mix", "test"], consumer, dict(env, MIX_ENV="test",
                LOOM_STORAGE="postgres" if args.postgres else "ets"))
            if mode == "git":
                lock = (consumer / "mix.lock").read_text()
                assert revision in lock, "consumer did not lock the exact SDK snapshot"
                # The consumer must use its fetched checkout, never the source
                # working tree that was available during the path build.
                shutil.rmtree(source)
                production = dict(env, MIX_ENV="prod", LOOM_MNESIA_DIR=str(scratch / "mnesia"))
                if args.postgres:
                    production['LOOM_PG_DATABASE'] = 'loom_pg4_embedded_release'
                run(["mix", "release"], consumer, production)
                release = consumer / "_build" / "prod" / "rel" / "embedded_host"
                libraries = {p.name.rsplit("-", 1)[0] for p in (release / "lib").iterdir()}
                assert {"loom_store", "loom_core", "loom_elixir", "mnesia", "epgsql", "pooler"} <= libraries
                assert not ({"loom", "loom_code", "loom_runtime", "loom_adapters", "loom_cli", "loom_tui"} & libraries)
                if args.postgres:
                    evaluation = (consumer / "scripts/qualify_release.exs").read_text()
                    boot = dict(production, RELEASE_DISTRIBUTION="none",
                                LOOM_EMBEDDED_RELEASE_EVIDENCE=str(scratch / "release-evidence.term"))
                    for phase in ['1', '2', 'crash', 'recover']:
                        boot['LOOM_EMBEDDED_RELEASE_PHASE'] = phase
                        command = [str(release / "bin/embedded_host"), "eval", evaluation]
                        # Do not print the entire evaluation script into the log.
                        print('PostgreSQL release phase ' + phase, flush=True)
                        result = subprocess.run(command, cwd=consumer, env=boot, timeout=90)
                        assert result.returncode == (73 if phase == 'crash' else 0), phase
                    continue
                # Boot twice against the same disk schema. This checks release
                # inclusion/start order, durable namespace recovery and queries.
                evaluation = '''
                  if EXPECTED_RUNS == 2 do
                    {:ok, _} = Application.ensure_all_started(:mnesia)
                    {:atomic, :ok} = :mnesia.create_table(:host_owned, attributes: [:key, :value], disc_copies: [node()])
                    :ok = :mnesia.dirty_write({:host_owned, :sentinel, :preserved})
                  end
                  {:ok, _} = Application.ensure_all_started(:embedded_host)
                  :ok = EmbeddedHost.run()
                  true = :mnesia.system_info(:is_running) == :yes
                  :non_existing = :code.which(:loom_runtime_local)
                  :non_existing = :code.which(:loom_planner)
                  :non_existing = :code.which(:loom_repo_manager)
                  :non_existing = :code.which(:loom_context)
                  :non_existing = :code.which(:loom_code_api)
                  {:ok, %{workflows: runs}} = Loom.list(EmbeddedHost.A, EmbeddedHost.context())
                  true = length(runs) == EXPECTED_RUNS
                  true = Enum.all?(runs, &(&1.status == :completed))
                  if EXPECTED_RUNS == 2 do
                    [{:host_owned, :sentinel, :preserved}] = :mnesia.dirty_read(:host_owned, :sentinel)
                  end
                  :ok = :mnesia.sync_log()
                  :ok = Application.stop(:embedded_host)
                  :stopped = :mnesia.stop()
                  [%{version: 1}, %{version: 2}, %{version: 3}, %{version: 4}, %{version: 5}, %{version: 6}, %{version: 7}, %{version: 8}, %{version: 9, sql: sql, checksum: checksum}] = :loom_pg_migrations.manifest()
                  true = byte_size(sql) > 0 and byte_size(checksum) == 64
                  IO.puts("Mnesia release fixture and packaged PostgreSQL migration passed")
                '''
                boot = dict(production, RELEASE_DISTRIBUTION="none")
                for count in range(1, 3):
                    run([str(release / "bin" / "embedded_host"), "eval", evaluation.replace("EXPECTED_RUNS", str(count))], consumer, boot)

        print(json.dumps({"result": "passed", "sdk_snapshot": revision,
                          "consumers": ["path", "git-pinned"], "release": "postgres, four boots, abrupt halt recovery" if args.postgres else "mnesia, two boots",
                          "coding_applications": []}), flush=True)


if __name__ == "__main__":
    main()
