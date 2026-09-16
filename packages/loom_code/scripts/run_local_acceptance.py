#!/usr/bin/env python3
"""Attempt a fully local objective-to-merge workflow: local planner, local
worker, local reviewer -- no cloud model calls at all.

Uses only installed local weights; never downloads a model or changes global
Ollama configuration. Planner and reviewer use loom_planner_adapter_ollama /
loom_review_adapter_ollama against a larger local model (qwen3.5, 9.7B); the
coding worker reuses the existing OpenCode/Phi-4 Mini profile from
run_phi4_acceptance.py. This is a verification attempt, not a proven-reliable
workflow -- see docs/internal/validation.md for the actual, honestly reported
outcome.

Build first: rebar3 escriptize && rebar3 release
Run: python3 scripts/run_local_acceptance.py --approve-fixture --timeout 900
All logs and the repository are retained under /tmp, including on failure.
"""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import tempfile
import time
import urllib.request

from run_live_acceptance import erlang_string, run, stop_fixture_workers, check_fixture

ROOT = Path(__file__).resolve().parents[3]
WORKER_MODEL = "phi4-mini-loom"
PLANNER_MODEL = "qwen3.5-loom"
WORKER_PARAMETERS = {"num_ctx": 4096, "num_batch": 64, "num_thread": 4,
                     "num_predict": 256, "temperature": 0,
                     "stop": ["<|end|>", "<|user|>", "<|system|>"]}


def manifest_relative(model, tag):
    return Path(f"manifests/registry.ollama.ai/library/{model}/{tag}")


def prepare_model_store(source, destination, model, tag):
    relative = manifest_relative(model, tag)
    manifest = json.loads((source / relative).read_text())
    blobs = [manifest["config"], *manifest["layers"]]
    for blob in blobs:
        name = blob["digest"].replace(":", "-")
        if not (source / "blobs" / name).is_file():
            raise RuntimeError(f"Installed {model}:{tag} blob is missing: {name}")
    (destination / relative).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source / relative, destination / relative)
    (destination / "blobs").mkdir(exist_ok=True)
    for blob in blobs:
        name = blob["digest"].replace(":", "-")
        target = destination / "blobs" / name
        if not target.exists():
            target.symlink_to((source / "blobs" / name).resolve())
    return manifest


def opencode_config(base_url):
    model = f"ollama/{WORKER_MODEL}"
    return {
        "$schema": "https://opencode.ai/config.json",
        "model": model, "small_model": model, "enabled_providers": ["ollama"],
        "autoupdate": False, "snapshot": False, "share": "disabled",
        "default_agent": "loom-fixture", "compaction": {"auto": False},
        "plugin": [(ROOT / "packages/loom_code/scripts/opencode_phi4_compact.mjs").as_uri()],
        "agent": {
            "title": {"disable": True}, "summary": {"disable": True},
            "loom-fixture": {
                "description": "Complete one tiny Loom task in its Git worktree",
                "mode": "primary", "model": model, "steps": 8, "temperature": 0,
                "prompt": "You are a coding worker in an already prepared Git worktree. "
                    "Keep the CURRENT branch. Allowed commands: cat, printf, git status, "
                    "git diff, git add, git commit, sh verify.sh. Use printf to write files. "
                    "Read the task files, edit them, verify, and commit the changes. "
                    "Use relative paths. Call one bash command at a time. "
                    'A tool call is ONLY a JSON array: '
                    '[{"name":"bash","arguments":{"command":"pwd"}}]. '
                    "After committing successfully, report completion in one sentence.",
                "permission": {"*": "deny", "bash": {
                    "*": "deny", "git status*": "allow", "git diff*": "allow",
                    "git add *": "allow", "git commit *": "allow", "git log*": "allow",
                    "cat *": "allow", "printf *": "allow", "sh verify.sh": "allow",
                    "pwd": "allow", "ls*": "allow"}},
            },
        },
        "provider": {"ollama": {
            "npm": "@ai-sdk/openai-compatible", "name": "Private local worker",
            "options": {"baseURL": base_url + "/v1"},
            "models": {WORKER_MODEL: {"name": "Phi-4 Mini (local worker)",
                               "temperature": True,
                               "limit": {"context": 4096, "output": 256}}},
        }},
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--timeout", type=int, default=900, help="Overall execution deadline in seconds")
    parser.add_argument("--approve-fixture", action="store_true")
    parser.add_argument("--models-dir", type=Path, default=Path(
        os.environ.get("OLLAMA_MODELS", str(Path.home() / ".ollama/models"))))
    args = parser.parse_args()
    if args.timeout < 1:
        parser.error("timeout must be positive")
    for command in ("erl", "erlc", "git", "ollama", "opencode"):
        if not shutil.which(command):
            parser.error(f"Missing command: {command}")
    cli = ROOT / "_build/default/bin/loom-code"
    release = ROOT / "_build/default/rel/loom_code"
    if not cli.exists() or not release.exists():
        parser.error("Build first: rebar3 escriptize && rebar3 release")
    args.models_dir = args.models_dir.resolve()
    workspace = Path(tempfile.mkdtemp(prefix="loom-local-", dir="/tmp"))
    print(f"Local acceptance workspace: {workspace}", flush=True)
    processes = []
    logs = []
    deadline = time.monotonic() + args.timeout

    def start(argv, env, logname, cwd=None):
        log = (workspace / logname).open("w")
        logs.append(log)
        process = subprocess.Popen(argv, cwd=cwd or workspace, env=env, stdout=log,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        processes.append(process)
        return process

    try:
        model_store = workspace / "models"
        prepare_model_store(args.models_dir, model_store, "phi4-mini", "latest")
        prepare_model_store(args.models_dir, model_store, "qwen3.5", "4b")
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        base_url = f"http://127.0.0.1:{port}"
        ollama_env = os.environ.copy()
        ollama_env.update({
            "OLLAMA_HOST": f"127.0.0.1:{port}", "OLLAMA_MODELS": str(model_store),
            "OLLAMA_KEEP_ALIVE": "60s", "OLLAMA_MAX_LOADED_MODELS": "1",
            "OLLAMA_MAX_QUEUE": "4", "OLLAMA_NUM_PARALLEL": "1", "OLLAMA_NO_CLOUD": "1",
            "OLLAMA_NOPRUNE": "1", "OLLAMA_FLASH_ATTENTION": "1", "OLLAMA_KV_CACHE_TYPE": "q8_0",
        })
        server = start(["ollama", "serve"], ollama_env, "ollama.log")
        for _ in range(30):
            if server.poll() is not None:
                raise RuntimeError("Private Ollama startup failed; inspect ollama.log")
            try:
                with urllib.request.urlopen(base_url + "/api/tags", timeout=1):
                    break
            except OSError:
                time.sleep(1)
        else:
            raise RuntimeError("Private Ollama startup timed out")

        def create_profile(name, source_model, parameters, template=None):
            body = {"model": name, "from": source_model, "parameters": parameters, "stream": False}
            if template is not None:
                body["template"] = template
            request = urllib.request.Request(base_url + "/api/create", data=json.dumps(body).encode(),
                                              headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(request, timeout=60) as response:
                if json.load(response).get("status") != "success":
                    raise RuntimeError(f"Creating private profile {name} failed")

        create_profile(WORKER_MODEL, "phi4-mini", WORKER_PARAMETERS,
                       (ROOT / "packages/loom_code/scripts/phi4_tools.gotmpl").read_text())
        create_profile(PLANNER_MODEL, "qwen3.5:4b", {"num_ctx": 8192, "num_predict": 4096, "temperature": 0})

        env = os.environ.copy()
        env["ERL_FLAGS"] = "+S 2:2"
        repo = workspace / "repo"
        shutil.copytree(ROOT / "packages/loom_code/test/fixtures/toy_repo", repo)
        run(["git", "init", "-b", "main", str(repo)])
        run(["git", "-C", str(repo), "config", "user.name", "Loom acceptance"])
        run(["git", "-C", str(repo), "config", "user.email", "loom-acceptance@example.invalid"])
        run(["git", "-C", str(repo), "add", "."])
        run(["git", "-C", str(repo), "commit", "-m", "Initialize local-workflow fixture"])
        base = run(["git", "-C", str(repo), "rev-parse", "HEAD"]).strip()
        env["LOOM_COOKIE"] = "loom_local_" + workspace.name.replace("-", "_")
        node = "loom_local_" + str(os.getpid())
        env["LOOM_NODE"] = node + "@" + socket.gethostname().split(".")[0]
        env["LOOM_LIVE_SNAPSHOT"] = str(workspace / "snapshot.json")
        env["LOOM_APPROVED_BY"] = "loom-fixture-acceptance"
        (workspace / "opencode.json").write_text(json.dumps(opencode_config(base_url), indent=2))
        env["OLLAMA_HOST"] = f"127.0.0.1:{port}"
        env["OPENCODE_CONFIG"] = str(workspace / "opencode.json")
        env["XDG_CONFIG_HOME"] = str(workspace / "xdg-config")
        env["OPENCODE_DISABLE_DEFAULT_PLUGINS"] = "true"
        worker_options = ("#{timeout_ms => 300000, model => " + erlang_string(f"ollama/{WORKER_MODEL}") +
                          ", extra_args => [" + erlang_string("--format") + ", " + erlang_string("json") + "]}")
        planner_adapter_options = ("#{model => " + erlang_string(PLANNER_MODEL) +
                                   ", base_url => " + erlang_string(base_url) +
                                   ", timeout_ms => 300000, context_length => 8192, max_tokens => 4096}")
        sys_config = f'''[
{{loom_code, [
  {{capacity, #{{max_workers => 1}}}},
  {{planner, #{{adapter => loom_planner_adapter_ollama, worker_type => opencode,
    adapter_options => {planner_adapter_options}, max_tasks => 1, max_attempts => 1,
    project_options => #{{
      repo_path => {erlang_string(repo)}, worktrees_root => {erlang_string(workspace / 'worktrees')},
      base_ref => "main", target_branch => "main",
      scheduler_enabled => true, worker_adapter => loom_adapter_opencode,
      worker_options => {worker_options},
      validation_enabled => true,
      validation_commands => [#{{name => "fixture", command => "sh", args => ["verify.sh"], timeout_ms => 10000}}],
      review_enabled => true, review_adapter => loom_review_adapter_ollama,
      review_options => {planner_adapter_options},
      merge_enabled => true, rebase => true
    }}
  }}}}
]}}
].
'''
        (workspace / "sys.config").write_text(sys_config)
        run(["erlc", "-o", str(workspace), str(ROOT / "packages/loom_code/scripts/loom_live_observer.erl")])
        ebins = sorted(str(path) for path in (release / "lib").glob("*/ebin"))
        node_process = start(["erl", "+S", "2:2", "-noshell", "-sname", node,
                              "-setcookie", env["LOOM_COOKIE"], "-config", str(workspace / "sys"),
                              "-pa", *ebins, str(workspace), "-s", "loom_live_observer", "run"], env, "loom.log")
        for _ in range(30):
            if Path(env["LOOM_LIVE_SNAPSHOT"]).exists():
                break
            if node_process.poll() is not None:
                raise RuntimeError("Loom startup failed; see loom.log")
            time.sleep(1)
        else:
            raise RuntimeError("Loom startup timed out")
        print(f"Submitting objective: planner=Ollama/{PLANNER_MODEL}; reviewer=Ollama/{PLANNER_MODEL}; "
              f"worker=opencode/Ollama/{WORKER_MODEL}", flush=True)
        objective = ROOT / "packages/loom_code/test/fixtures/toy_objective.md"
        submitted = run([str(cli), "submit", str(objective)], env=env,
                        timeout=max(1, deadline - time.monotonic()))
        (workspace / "submit.log").write_text(submitted)
        print(submitted.strip(), flush=True)
        match = re.search(r"Submitted project (\S+)", submitted)
        if not match:
            raise RuntimeError(f"Planning failed or produced no project; submit output: {submitted!r}")
        project_id = match.group(1)
        approved = False
        last_state = None
        while time.monotonic() < deadline:
            if node_process.poll() is not None:
                raise RuntimeError("Loom stopped unexpectedly")
            snapshot = json.loads(Path(env["LOOM_LIVE_SNAPSHOT"]).read_text())
            matches = [s for s in snapshot["projects"] if s["project"]["id"] == project_id]
            if not matches:
                time.sleep(1)
                continue
            status = matches[0]
            states = [t["status"] for t in status["tasks"]]
            if states != last_state:
                print("Task states: " + ", ".join(states), flush=True)
                last_state = states
            if any(s in ("failed", "cancelled", "escalated_for_human_review") for s in states):
                raise RuntimeError("Task failed or escalated; inspect snapshot.json and loom.log")
            for task in status["tasks"]:
                if "approve" in task["available_actions"] and not approved:
                    (workspace / "before-approval.json").write_text(json.dumps(status, indent=2))
                    if not args.approve_fixture:
                        raise RuntimeError("Merge gate reached. Rerun with --approve-fixture to permit verified fixture approval")
                    worktree = Path(bytes(task["worktree"]).decode() if isinstance(task["worktree"], list) else task["worktree"])
                    check_fixture(worktree, base)
                    run(["sh", "verify.sh"], cwd=worktree)
                    assert run(["git", "-C", str(repo), "rev-parse", "main"]).strip() == base, "Merged before approval"
                    print(run([str(cli), "approve", task["id"]], env=env).strip(), flush=True)
                    approved = True
            if status["project"]["status"] == "completed":
                assert approved, "Completed without exercising approval"
                check_fixture(repo, base, "main")
                run(["sh", "verify.sh"], cwd=repo)
                (workspace / "result.json").write_text(json.dumps({"status": "passed",
                    "planner": f"ollama/{PLANNER_MODEL}", "reviewer": f"ollama/{PLANNER_MODEL}",
                    "worker": f"opencode/ollama/{WORKER_MODEL}",
                    "project_id": project_id, "base_commit": base,
                    "merged_commit": run(["git", "-C", str(repo), "rev-parse", "main"]).strip(),
                    "elapsed_seconds": args.timeout - (deadline - time.monotonic())}, indent=2))
                print(f"PASS: fully local objective planned, coded, validated, reviewed, approved, and merged "
                      f"with no cloud calls. Evidence: {workspace}", flush=True)
                return
            time.sleep(2)
        raise TimeoutError("Local acceptance deadline exceeded")
    finally:
        for process in reversed(processes):
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        for process in reversed(processes):
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
        for log in logs:
            log.close()
        stop_fixture_workers(workspace)
        print(f"Logs and repository retained at {workspace}", flush=True)


if __name__ == "__main__":
    try:
        main()
    except (Exception, KeyboardInterrupt) as exc:
        print(f"FAIL: {exc}", flush=True)
        if isinstance(exc, subprocess.CalledProcessError):
            print(exc.output, flush=True)
        raise SystemExit(1)
