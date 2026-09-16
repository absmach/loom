#!/usr/bin/env python3
"""Live worker-to-planner clarification in a disposable Git repository.

Build first: rebar3 escriptize && rebar3 release
Run: python3 scripts/run_clarification_acceptance.py --approve-fixture

A real Claude worker asks a blocking clarification question addressed to the
planner (loom_ask_question, recipient: planner) before writing the file the
objective asks for; a real Claude question_planner answers it from the
objective's own stated policy. All logs and the repository are retained
under /tmp, including on failure.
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

from run_live_acceptance import erlang_string, run, stop_fixture_workers

ROOT = Path(__file__).resolve().parents[3]


def check_fixture(repo, base, value, ref="HEAD"):
    def git(*args):
        return run(["git", "-C", str(repo), *args])
    assert git("show", f"{ref}:retry_limit.txt") == value, "Wrong retry_limit.txt contents"
    assert value in git("show", f"{ref}:CHANGELOG.md"), "CHANGELOG.md does not mention the confirmed value"
    changed = set(git("diff", "--name-only", base, ref).splitlines())
    assert changed == {"retry_limit.txt", "CHANGELOG.md"}, f"Unexpected changes: {changed}"
    assert not git("status", "--porcelain"), "Uncommitted changes remain"
    assert git("rev-list", "--count", f"{base}..{ref}").strip() != "0", "No agent commit"


def find_planner_answer(status):
    for request in status.get("context_requests", []):
        if request.get("recipient") == "planner" and request.get("blocking"):
            return request
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--timeout", type=int, default=600, help="Overall execution deadline in seconds")
    parser.add_argument("--approve-fixture", action="store_true")
    args = parser.parse_args()
    if args.timeout < 1:
        parser.error("timeout must be positive")
    for command in ("erl", "erlc", "git", "claude"):
        if not shutil.which(command):
            parser.error(f"Missing command: {command}")
    cli = ROOT / "_build/default/bin/loom-code"
    release = ROOT / "_build/default/rel/loom_code"
    if not cli.exists() or not release.exists():
        parser.error("Build first: rebar3 escriptize && rebar3 release")
    workspace = Path(tempfile.mkdtemp(prefix="loom-clarify-", dir="/tmp"))
    print(f"Clarification acceptance workspace: {workspace}", flush=True)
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
        repo = workspace / "repo"
        shutil.copytree(ROOT / "packages/loom_code/test/fixtures/clarification_repo", repo)
        run(["git", "init", "-b", "main", str(repo)])
        run(["git", "-C", str(repo), "config", "user.name", "Loom acceptance"])
        run(["git", "-C", str(repo), "config", "user.email", "loom-acceptance@example.invalid"])
        run(["git", "-C", str(repo), "add", "."])
        run(["git", "-C", str(repo), "commit", "-m", "Initialize clarification fixture"])
        base = run(["git", "-C", str(repo), "rev-parse", "HEAD"]).strip()
        env["LOOM_COOKIE"] = "loom_clarify_" + workspace.name.replace("-", "_")
        node = "loom_clarify_" + str(os.getpid())
        env["LOOM_NODE"] = node + "@" + socket.gethostname().split(".")[0]
        env["LOOM_LIVE_SNAPSHOT"] = str(workspace / "snapshot.json")
        env["LOOM_APPROVED_BY"] = "loom-fixture-acceptance"
        extra_args = ["--allowedTools", "Bash(git *)", "Bash(sh verify.sh)",
                      "--tools", "Read,Edit,Write,Bash", "--strict-mcp-config",
                      "--disable-slash-commands"]
        worker_options = ("#{timeout_ms => 300000, mcp => #{command => " + erlang_string(cli) + "}, "
                          "extra_args => [" + ", ".join(map(erlang_string, extra_args)) + "]}")
        sys_config = f'''[
{{loom_code, [
  {{capacity, #{{max_workers => 1}}}},
  {{planner, #{{adapter => loom_planner_adapter_claude, worker_type => claude,
    adapter_options => #{{runtime_options => #{{timeout_ms => 180000, cwd => {erlang_string(repo)}}}}},
    max_tasks => 1, max_attempts => 3,
    project_options => #{{
      repo_path => {erlang_string(repo)}, worktrees_root => {erlang_string(workspace / 'worktrees')},
      base_ref => "main", target_branch => "main",
      scheduler_enabled => true, worker_adapter => loom_adapter_claude,
      worker_options => {worker_options},
      question_planner => #{{
        adapter => loom_planner_adapter_claude,
        adapter_options => #{{command => "claude", runtime_options => #{{timeout_ms => 60000}}}},
        max_questions => 10, timeout_ms => 60000
      }},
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
        print("Submitting objective: planner=Claude; question_planner=Claude; reviewer=Claude; worker=claude", flush=True)
        objective = ROOT / "packages/loom_code/test/fixtures/clarification_objective.md"
        submitted = run([str(cli), "submit", str(objective)], env=env,
                        timeout=max(1, deadline - time.monotonic()))
        (workspace / "submit.log").write_text(submitted)
        print(submitted.strip(), flush=True)
        project_id = re.search(r"Submitted project (\S+) \(1 tasks\)", submitted).group(1)
        approved = False
        saw_waiting_for_context = False
        confirmed_value = None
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
            if "waiting_for_context" in states:
                saw_waiting_for_context = True
            if any(s in ("failed", "cancelled", "escalated_for_human_review") for s in states):
                raise RuntimeError("Task failed or escalated; inspect snapshot.json and loom.log")
            if confirmed_value is None:
                request = find_planner_answer(status)
                if request is not None and request.get("status") == "resolved":
                    if request.get("planner_status") != "answered":
                        raise RuntimeError(
                            f"Planner did not answer the clarification question "
                            f"(planner_status={request.get('planner_status')}, "
                            f"planner_reason={request.get('planner_reason')}); "
                            "it deferred to the operator instead"
                        )
                    answer = request.get("answer") or ""
                    match = re.search(r"\b(3|5)\b", answer)
                    if not match:
                        raise RuntimeError(f"Could not parse 3 or 5 from planner answer: {answer!r}")
                    confirmed_value = match.group(1)
                    print(f"Planner answered the clarification question: {answer!r} -> confirmed {confirmed_value}", flush=True)
            for task in status["tasks"]:
                if "approve" in task["available_actions"] and not approved:
                    if confirmed_value is None:
                        raise RuntimeError("Reached merge approval without a resolved planner clarification")
                    (workspace / "before-approval.json").write_text(json.dumps(status, indent=2))
                    (workspace / "tui.log").write_text(run([str(cli), "tui"], env=env))
                    if not args.approve_fixture:
                        raise RuntimeError("Merge gate reached. Rerun with --approve-fixture to permit verified fixture approval")
                    worktree = Path(bytes(task["worktree"]).decode() if isinstance(task["worktree"], list) else task["worktree"])
                    check_fixture(worktree, base, confirmed_value)
                    run(["sh", "verify.sh"], cwd=worktree)
                    assert run(["git", "-C", str(repo), "rev-parse", "main"]).strip() == base, "Merged before approval"
                    print(run([str(cli), "approve", task["id"]], env=env).strip(), flush=True)
                    approved = True
            if status["project"]["status"] == "completed":
                assert approved, "Completed without exercising approval"
                assert saw_waiting_for_context, "Task never entered waiting_for_context; the blocking path was not exercised"
                check_fixture(repo, base, confirmed_value, "main")
                run(["sh", "verify.sh"], cwd=repo)
                sent = any(e["type"] == "notification_sent" and e["payload"].get("type") == "project_completed"
                           for e in status["events"])
                if sent:
                    (workspace / "result.json").write_text(json.dumps({"status": "passed",
                        "confirmed_retry_limit": confirmed_value, "planner": "claude", "reviewer": "claude",
                        "question_planner": "claude", "worker": "claude",
                        "project_id": project_id, "base_commit": base,
                        "merged_commit": run(["git", "-C", str(repo), "rev-parse", "main"]).strip(),
                        "elapsed_seconds": args.timeout - (deadline - time.monotonic())}, indent=2))
                    print(f"PASS: worker asked a blocking clarification question, the planner answered it, "
                          f"and the resumed task used that answer end to end. Evidence: {workspace}", flush=True)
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
