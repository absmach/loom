#!/usr/bin/env python3
"""Real, cloud-backed objective-to-merge acceptance in a disposable toy repository.

Build first: rebar3 escriptize && rebar3 release
Run: python3 scripts/run_live_acceptance.py --approve-fixture
The approval flag permits only the exact fixture change after validation/review.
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

ROOT = Path(__file__).resolve().parents[1]


def run(args, *, cwd=None, env=None, timeout=30):
    return subprocess.check_output(args, cwd=cwd, env=env, timeout=timeout,
                                   stderr=subprocess.STDOUT, text=True)


def erlang_string(value):
    # Passed directly to Erlang, never through a shell.
    return json.dumps(str(value), ensure_ascii=False)


def stop_fixture_workers(workspace):
    # Erlang port programs may establish separate process groups. On Linux,
    # stop leftover processes only after verifying their cwd is in this run's
    # unique workspace (including planner/reviewer processes). Never match a
    # global agent executable name.
    prefix = str(workspace) + "/"
    for entry in Path("/proc").glob("[0-9]*"):
        try:
            cwd = os.readlink(entry / "cwd")
            if cwd == str(workspace) or cwd.startswith(prefix):
                os.kill(int(entry.name), signal.SIGKILL)
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            pass


def check_fixture(repo, base, ref="HEAD"):
    def git(*args):
        return run(["git", "-C", str(repo), *args])
    assert git("show", f"{ref}:counter.txt") == "1\n", "Wrong counter contents"
    assert git("show", f"{ref}:CHANGELOG.md") in ("Counter initialized to 1.", "Counter initialized to 1.\n"), "Wrong changelog"
    changed = set(git("diff", "--name-only", base, ref).splitlines())
    assert changed == {"counter.txt", "CHANGELOG.md"}, f"Unexpected changes: {changed}"
    assert not git("status", "--porcelain"), "Uncommitted changes remain"
    assert git("rev-list", "--count", f"{base}..{ref}").strip() != "0", "No agent commit"
    modes = [line.split()[0] for line in git("ls-tree", ref, "counter.txt", "CHANGELOG.md").splitlines()]
    assert modes == ["100644", "100644"], f"Unexpected file modes: {modes}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--worker", choices=("claude", "codex", "opencode", "antigravity", "mistral"), default="claude")
    parser.add_argument("--model", help="Worker's cloud model; otherwise use CLI default")
    parser.add_argument("--timeout", type=int, default=600, help="Overall execution deadline in seconds")
    parser.add_argument("--approve-fixture", action="store_true")
    args = parser.parse_args()
    if args.timeout < 1:
        parser.error("timeout must be positive")
    commands = {"claude": "claude", "codex": "codex", "opencode": "opencode",
                "antigravity": "agy", "mistral": "vibe"}
    for command in {"erl", "erlc", "git", "claude", commands[args.worker]}:
        if not shutil.which(command):
            parser.error(f"Missing command: {command}")
    cli = ROOT / "_build/default/bin/loom"
    release = ROOT / "_build/default/rel/loom"
    if not cli.exists() or not release.exists():
        parser.error("Build first: rebar3 escriptize && rebar3 release")
    workspace = Path(tempfile.mkdtemp(prefix="loom-live-", dir="/tmp"))
    print(f"Live acceptance workspace: {workspace}", flush=True)
    processes = []
    logs = []
    deadline = time.monotonic() + args.timeout

    def start(argv, env, logname):
        log = (workspace / logname).open("w")
        logs.append(log)
        process = subprocess.Popen(argv, cwd=workspace, env=env, stdout=log,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        processes.append(process)
        return process

    try:
        env = os.environ.copy()
        env["ERL_FLAGS"] = "+S 2:2"
        # Planning/review use Claude's cloud service. Never start Ollama or pull models.
        (workspace / "agents.json").write_text(json.dumps({
            "worker": args.worker, "model": args.model or "CLI default",
            "planner": "claude", "reviewer": "claude",
        }, indent=2))
        repo = workspace / "repo"
        shutil.copytree(ROOT / "test/fixtures/toy_repo", repo)
        run(["git", "init", "-b", "main", str(repo)])
        run(["git", "-C", str(repo), "config", "user.name", "Loom acceptance"])
        run(["git", "-C", str(repo), "config", "user.email", "loom-acceptance@example.invalid"])
        run(["git", "-C", str(repo), "add", "."])
        run(["git", "-C", str(repo), "commit", "-m", "Initialize acceptance fixture"])
        base = run(["git", "-C", str(repo), "rev-parse", "HEAD"]).strip()
        env["LOOM_COOKIE"] = "loom_live_" + workspace.name.replace("-", "_")
        node = "loom_live_" + str(os.getpid())
        env["LOOM_NODE"] = node + "@" + socket.gethostname().split(".")[0]
        env["LOOM_LIVE_SNAPSHOT"] = str(workspace / "snapshot.json")
        env["LOOM_APPROVED_BY"] = "loom-fixture-acceptance"
        extra_args = {
            "claude": ["--allowedTools", "Bash(git *)", "Bash(sh verify.sh)",
                       "--tools", "Read,Edit,Write,Bash", "--strict-mcp-config",
                       "--disable-slash-commands"],
            "codex": ["--ephemeral", "--approve-for-me", "--add-dir", str(repo / ".git")],
            "opencode": ["--format", "json"],
            "antigravity": ["--mode", "accept-edits", "--disable-slash-commands", "--add-dir", str(repo / ".git")],
            "mistral": ["--agent", "accept-edits", "--max-turns", "20",
                        "--enabled-tools", "bash", "--enabled-tools", "read_file",
                        "--enabled-tools", "write_file", "--enabled-tools", "edit",
                        "--add-dir", str(repo / ".git")],
        }[args.worker]
        worker_options = "#{timeout_ms => 300000, extra_args => [" + ", ".join(map(erlang_string, extra_args)) + "]"
        if args.model:
            worker_options += ", model => " + erlang_string(args.model)
        if args.worker == "mistral":
            tool_settings = json.dumps({"bash": {"allowlist": [
                "git", "sh verify.sh", "cd", "echo", "printf", "xxd", "test", "[",
                "basename", "cat", "comm", "cut", "date", "diff", "dirname", "du", "file",
                "find", "fmt", "fold", "grep", "head", "join", "less", "ls", "md5sum",
                "more", "nl", "od", "paste", "pwd", "readlink", "sha1sum", "sha256sum",
                "shasum", "sort", "stat", "sum", "tac", "tail", "tr", "uname", "uniq",
                "wc", "which"]}})
            worker_options += ', runtime_options => #{env => #{"VIBE_TOOLS" => ' + erlang_string(tool_settings) + '}}'
        worker_options += "}"
        sys_config = f'''[
{{loom, [
  {{capacity, #{{max_workers => 1}}}},
  {{planner, #{{adapter => loom_planner_adapter_claude, worker_type => {args.worker},
    adapter_options => #{{runtime_options => #{{timeout_ms => 180000, cwd => {erlang_string(repo)}}}}}, max_tasks => 1, max_attempts => 1,
    project_options => #{{
      repo_path => {erlang_string(repo)}, worktrees_root => {erlang_string(workspace / 'worktrees')},
      base_ref => "main", target_branch => "main",
      scheduler_enabled => true, worker_adapter => loom_adapter_{args.worker},
      worker_options => {worker_options},
      validation_enabled => true,
      validation_commands => [#{{name => "fixture", command => "sh", args => ["verify.sh"], timeout_ms => 10000}}],
      review_enabled => true, review_adapter => loom_review_adapter_claude, review_options => #{{runtime_options => #{{timeout_ms => 180000}}}},
      merge_enabled => true, rebase => true
    }}
  }}}}
]}}
].
'''
        (workspace / "sys.config").write_text(sys_config)
        run(["erlc", "-o", str(workspace), str(ROOT / "scripts/loom_live_observer.erl")])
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
        print(f"Submitting objective: planner=Claude; reviewer=Claude; worker={args.worker}/{args.model or 'CLI default'}", flush=True)
        submitted = run([str(cli), "submit", str(ROOT / "test/fixtures/toy_objective.md")], env=env,
                        timeout=max(1, deadline - time.monotonic()))
        (workspace / "submit.log").write_text(submitted)
        print(submitted.strip(), flush=True)
        project_id = re.search(r"Submitted project (\S+) \(1 tasks\)", submitted).group(1)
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
                    (workspace / "tui.log").write_text(run([str(cli), "tui"], env=env))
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
                sent = any(e["type"] == "notification_sent" and e["payload"].get("type") == "project_completed"
                           for e in status["events"])
                if sent:
                    (workspace / "result.json").write_text(json.dumps({"status": "passed", "model": args.model,
                        "worker": args.worker, "planner": "claude", "reviewer": "claude",
                        "project_id": project_id, "base_commit": base,
                        "merged_commit": run(["git", "-C", str(repo), "rev-parse", "main"]).strip(),
                        "elapsed_seconds": args.timeout - (deadline - time.monotonic())}, indent=2))
                    print(f"PASS: objective planned, coded, validated, reviewed, approved, merged and notified. Evidence: {workspace}", flush=True)
                    return
            time.sleep(2)
        raise TimeoutError("Live acceptance deadline exceeded")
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
