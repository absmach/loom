#!/usr/bin/env python3
"""Live Phase 3 repair and unmet-objective fixtures in disposable Git repositories.

Build: rebar3 escriptize && rebar3 release
Run: python3 scripts/run_phase3_acceptance.py --approve-fixture

Initial plans and one bad commit are deterministic fixture inputs. Claude performs
repair, resumed coding, review and repository-grounded objective assessment.
Approval is limited to the exact fixture files after validation and review.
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
CHANGELOG = "Counter initialized to 1.\n"


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n")


def original_objective(workspace):
    original = json.loads((workspace / "initial-objective.json").read_text())
    # Initial planning adds repository context beside the unchanged objective.
    original.pop("repository_context", None)
    return original


def git(repo, *args):
    return run(["git", "-C", str(repo), *args])


def assert_tree(repo, base, *, changelog):
    assert git(repo, "show", "HEAD:counter.txt") == "1\n", "Counter is not exactly 1\\n"
    expected = {"counter.txt"}
    if changelog:
        expected.add("CHANGELOG.md")
        assert git(repo, "show", "HEAD:CHANGELOG.md") == CHANGELOG, "Unexpected changelog"
    changed = set(git(repo, "diff", "--name-only", base, "HEAD").splitlines())
    assert changed == expected, f"Unexpected fixture changes: {changed}"
    assert not git(repo, "status", "--porcelain"), "Uncommitted fixture changes"
    for line in git(repo, "ls-tree", "HEAD", *sorted(expected)).splitlines():
        assert line.split()[0] == "100644", f"Unexpected file mode: {line}"
    run(["sh", "verify.sh"], cwd=repo)


def reads(evidence):
    assert evidence.get("mode") == "mcp", "Missing real MCP assessment evidence"
    return {c["arguments"]["path"] for c in evidence["tool_calls"]
            if c["status"] == "ok" and c["tool"] == "loom_read_file"}


def assessment_reads(entry, workspace):
    round_number = entry["round"]
    raw = json.loads((workspace / f"acceptance-{round_number}-result.json").read_text())
    package = json.loads((workspace / f"acceptance-{round_number}-package.json").read_text())
    assert raw["status"] == "ok", "Assessment did not return a result"
    response = raw["result"]
    assert response["decision"] == entry["decision"], "Stored assessment differs from the model result"
    revision = entry["baseline_revision"]
    assert package["repository_context"]["baseline_revision"] == revision
    assert response["planning_context"]["baseline_revision"] == revision
    assert entry["evidence"]["baseline_revision"] == revision
    assert package["objective"] == original_objective(workspace), "The assessor received a changed objective"
    return reads(response["planning_context"])


def assert_approved_merges(status, approved):
    merged = {m["task_id"] for m in status["merges"] if m["status"] == "completed"}
    assert merged == approved, "Integrated tasks differ from the individually approved candidates"
    assert all(m["approved_by"] == "loom-phase3-fixture" for m in status["merges"]
               if m["status"] == "completed"), "Unexpected merge approval identity"


def text_value(value):
    return bytes(value).decode() if isinstance(value, list) else value


def assert_completion_gate(status):
    events = status["events"]
    accepted = [e["id"] for e in events if e["type"] == "objective_accepted"]
    completed = [e["id"] for e in events if e["type"] == "project_completed"]
    notified = [e["id"] for e in events if e["type"] == "notification_sent"
                and e["payload"].get("type") == "project_completed"]
    assert not completed or (accepted and min(completed) > min(accepted)), \
        "Project completed before objective acceptance"
    assert not notified or (accepted and min(notified) > min(accepted)), \
        "Completion was notified before acceptance"
    if status["project"]["status"] == "completed":
        assert status["project"]["acceptance"]["status"] == "accepted", "Completion bypassed assessor"


def objective(scenario):
    additional = ("- Add CHANGELOG.md with exactly `Counter initialized to 1.` followed by a newline.\n"
                  "- If the initial graph omits the changelog, complete it in one follow-up coding task.\n") \
        if scenario == "unmet" else ""
    criterion = "- CHANGELOG.md contains exactly `Counter initialized to 1.` followed by a newline.\n" \
        if scenario == "unmet" else ""
    return f"""# Objective

Initialize the repository counter{' and document the change' if scenario == 'unmet' else ''}.

## Constraints

- Change counter.txt to exactly 1 followed by a newline.
{additional}- Do not modify README.md or verify.sh or add any other files.
- Commit all changes on task branches; use supervised approval to merge into main.

## Acceptance Criteria

- counter.txt contains exactly 1 followed by a newline in the integrated repository.
{criterion}
## Non-Goals

- No new dependencies, features or generated files.

## Requested By

loom-phase3-fixture

## Autonomy Level

supervised
"""


def config(repo, workspace, cli):
    planner = ("#{adapter => loom_phase3_fixture, timeout_ms => 150000, max_added_tasks => 2, "
               "adapter_options => #{runtime_options => #{timeout_ms => 150000, cwd => "
               + erlang_string(repo) + "}, mcp => #{command => " + erlang_string(cli)
               + ", timeout_ms => 150000, max_calls => 16, max_output_bytes => 65536}}")
    return f"""[
{{loom_code, [
  {{capacity, #{{max_workers => 1}}}},
  {{planner, #{{adapter => loom_phase3_fixture, worker_type => claude,
    adapter_options => #{{}}, max_tasks => 1, max_attempts => 3,
    project_options => #{{
      repo_path => {erlang_string(repo)}, worktrees_root => {erlang_string(workspace / 'worktrees')},
      base_ref => "main", target_branch => "main", scheduler_enabled => true,
      worker_adapter => loom_phase3_fixture,
      worker_options => #{{timeout_ms => 150000,
        extra_args => ["--allowedTools", "Bash(git *)", "Bash(sh verify.sh)",
          "--tools", "Read,Edit,Write,Bash", "--strict-mcp-config", "--mcp-config", "{{\\\"mcpServers\\\":{{}}}}",
          "--disable-slash-commands"]}},
      validation_enabled => true,
      validation_commands => [#{{name => "counter", command => "sh", args => ["verify.sh"], timeout_ms => 10000}}],
      review_enabled => true, review_adapter => loom_review_adapter_claude,
      review_options => #{{runtime_options => #{{timeout_ms => 150000}}}},
      merge_enabled => true, rebase => true,
      repair_planner => {planner}, max_replans => 2}},
      acceptance_planner => {planner}, max_rounds => 3}}
    }}
  }}}}
]}}
].
"""


def scenario_run(scenario, workspace, args, deadline):
    workspace.mkdir()
    repo = workspace / "repo"
    repo.mkdir()
    (repo / "counter.txt").write_text("0\n")
    (repo / "README.md").write_text("# Counter fixture\n\nTask validation: `sh verify.sh`. Keep this file unchanged.\n")
    (repo / "verify.sh").write_text('#!/bin/sh\nset -eu\n[ "$(cat counter.txt)" = "1" ]\n')
    git(repo, "init", "-b", "main")
    git(repo, "config", "user.name", "Loom acceptance")
    git(repo, "config", "user.email", "loom-acceptance@example.invalid")
    git(repo, "add", ".")
    git(repo, "commit", "-m", "Initialize Phase 3 fixture")
    base = git(repo, "rev-parse", "HEAD").strip()
    cli = ROOT / "_build/default/bin/loom-code"
    env = {**os.environ, "ERL_FLAGS": "+S 2:2", "LOOM_PHASE3_SCENARIO": scenario,
           "LOOM_PHASE3_EVIDENCE": str(workspace), "LOOM_LIVE_SNAPSHOT": str(workspace / "snapshot.json"),
           "LOOM_COOKIE": "loom_phase3_" + workspace.parent.name.replace("-", "_"),
           "LOOM_APPROVED_BY": "loom-phase3-fixture"}
    node = f"loom_phase3_{scenario}_{os.getpid()}"
    env["LOOM_NODE"] = node + "@" + socket.gethostname().split(".")[0]
    (workspace / "sys.config").write_text(config(repo, workspace, cli))
    (workspace / "objective.md").write_text(objective(scenario))
    run(["erlc", "-o", str(workspace), str(ROOT / "packages/loom_code/scripts/loom_live_observer.erl"),
         str(ROOT / "packages/loom_code/scripts/loom_phase3_fixture.erl")])
    ebins = sorted(str(p) for p in (ROOT / "_build/default/rel/loom_code/lib").glob("*/ebin"))
    with (workspace / "loom.log").open("w") as log:
        process = subprocess.Popen(["erl", "+S", "2:2", "-noshell", "-sname", node,
            "-setcookie", env["LOOM_COOKIE"], "-config", str(workspace / "sys"), "-pa", *ebins,
            str(workspace), "-s", "loom_live_observer", "run"], cwd=workspace, env=env,
            stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            snapshot_file = workspace / "snapshot.json"
            startup_deadline = min(deadline, time.monotonic() + 30)
            while not snapshot_file.exists():
                if process.poll() is not None or time.monotonic() >= startup_deadline:
                    raise RuntimeError(f"{scenario}: startup failed; see {workspace / 'loom.log'}")
                time.sleep(0.2)
            submitted = run([str(cli), "submit", str(workspace / "objective.md")], env=env,
                            timeout=max(1, deadline - time.monotonic()))
            (workspace / "submit.log").write_text(submitted)
            project_id = re.search(r"Submitted project (\S+) \(1 tasks\)", submitted).group(1)
            approved = set()
            main_revision = base
            last = None
            observed_events = {}
            while time.monotonic() < deadline:
                if process.poll() is not None:
                    raise RuntimeError(f"{scenario}: Loom stopped")
                matches = [s for s in json.loads(snapshot_file.read_text())["projects"]
                           if s["project"]["id"] == project_id]
                if not matches:
                    time.sleep(0.5)
                    continue
                status = matches[0]
                # API snapshots contain a rolling event window; retain the full
                # observed trace so later model calls cannot hide the failure.
                observed_events.update((event["id"], event) for event in status["events"])
                status["events"] = [observed_events[event_id] for event_id in sorted(observed_events)]
                write_json(workspace / "events.json", status["events"])
                assert_completion_gate(status)
                assert status["project"]["autonomy_level"] == "supervised", "Fixture autonomy changed"
                assert status["project"]["objective"] == original_objective(workspace), "Original objective changed"
                states = (status["project"]["status"], tuple(t["status"] for t in status["tasks"]))
                if states != last:
                    print(f"{scenario}: project={states[0]}, tasks={','.join(states[1])}", flush=True)
                    last = states
                for task in status["tasks"]:
                    if task["status"] in ("failed", "cancelled", "escalated_for_human_review"):
                        raise RuntimeError(f"{scenario}: task {task['id']} {task['status']}")
                    if "approve" in task["available_actions"] and task["id"] not in approved:
                        assert args.approve_fixture, "Pass --approve-fixture to approve exact validated fixture changes"
                        assert task["status"] == "completed", "Candidate task is still running"
                        assert task["validation_history"][-1]["status"] == "succeeded", "Candidate validation failed"
                        assert task["review_history"][-1]["verdict"] == "accept", "Candidate review did not accept"
                        worktree = Path(text_value(task["worktree"]))
                        candidate = git(worktree, "rev-parse", "HEAD").strip()
                        candidate_tree = git(worktree, "rev-parse", "HEAD^{tree}").strip()
                        needs_changelog = scenario == "unmet" and bool(approved)
                        assert_tree(worktree, base, changelog=needs_changelog)
                        assert git(repo, "rev-parse", "main").strip() == main_revision, "Merged before fixture approval"
                        assert git(worktree, "rev-parse", "HEAD").strip() == candidate, "Candidate changed during verification"
                        assert git(repo, "rev-parse", text_value(task["branch"])).strip() == candidate, "Task branch differs from verified candidate"
                        write_json(workspace / f"approval-{len(approved) + 1}.json", {
                            "task_id": task["id"], "candidate_commit": candidate, "candidate_tree": candidate_tree,
                            "target_before_approval": main_revision, "status": status})
                        print(run([str(cli), "approve", task["id"]], env=env).strip(), flush=True)
                        approved.add(task["id"])
                        main_revision = git(repo, "rev-parse", "main").strip()
                        assert git(repo, "rev-parse", "main^{tree}").strip() == candidate_tree, "Integrated tree differs from approved candidate"
                outcome = inspect_outcome(scenario, status, workspace, repo, base, approved)
                if outcome:
                    outcome.update(project_id=project_id, approved_tasks=sorted(approved), base_commit=base,
                                   integrated_commit=git(repo, "rev-parse", "main").strip())
                    write_json(workspace / "result.json", outcome)
                    return outcome
                time.sleep(1)
            raise TimeoutError(f"{scenario}: deadline exceeded")
        finally:
            try:
                os.killpg(process.pid, signal.SIGTERM)
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
            except ProcessLookupError:
                pass
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
            stop_fixture_workers(workspace)


def inspect_outcome(scenario, status, workspace, repo, base, approved):
    project = status["project"]
    acceptance = project["acceptance"]
    history = acceptance.get("history", [])
    if scenario == "unmet" and history:
        first = history[0]
        assert first.get("decision") in ("followup", "operator"), "Assessor accepted deliberately unmet objective"
        assert "counter.txt" in assessment_reads(first, workspace), "Assessor did not inspect integrated counter"
        first_revision = first["baseline_revision"]
        assert git(repo, "show", f"{first_revision}:counter.txt") == "1\n"
        assert not git(repo, "ls-tree", "--name-only", first_revision, "--", "CHANGELOG.md"), \
            "The supposedly unmet changelog was already present at initial assessment"
        reports = first.get("criteria", [])
        changelog = next((c for c in reports if c["index"] == 2), {})
        assert changelog.get("status") in ("unmet", "unknown"), "Assessor did not identify the missing changelog criterion"
        if project["status"] == "escalated_for_human_review":
            assert first["decision"] == "operator", "Infrastructure failure is not valid unmet-objective evidence"
            assert not any(e["type"] == "project_completed" for e in status["events"])
            assert len(approved) == len(status["tasks"]) == 1, "Unmet fixture did not finish its initial graph"
            assert_approved_merges(status, approved)
            assert_tree(repo, base, changelog=False)
            if not any(e["type"] == "notification_sent" and e["payload"].get("type") == "objective_acceptance_escalated"
                       for e in status["events"]):
                return None
            return {"status": "passed", "outcome": "unmet_objective_escalated", "acceptance_rounds": len(history)}
    if project["status"] == "escalated_for_human_review":
        raise RuntimeError(f"{scenario}: assessment escalated unexpectedly: {acceptance.get('reason')}")
    if project["status"] != "completed":
        return None
    assert approved and len(approved) == len(status["tasks"]), "A task integrated without its own approval"
    assert_approved_merges(status, approved)
    assert history and history[-1]["decision"] == "accepted"
    final_reads = assessment_reads(history[-1], workspace)
    assert "counter.txt" in final_reads
    assert history[-1]["baseline_revision"] == git(repo, "rev-parse", "main").strip(), "Acceptance does not cover current main"
    if scenario == "repair":
        initial = next(t for t in status["tasks"] if t["id"].endswith("/counter"))
        assert initial["repair_history"] and len(initial["execution_history"]) >= 2, "No repair and retry evidence"
        assert initial["validation_history"][0]["status"] == "failed", "Injected work did not fail normal validation"
        assert initial["validation_history"][-1]["status"] == "succeeded", "Repaired task did not pass validation"
        failure_ids = [e["id"] for e in status["events"]
                       if e["type"] == "validation_failed" and e["task_id"] == initial["id"]]
        repair_ids = [e["id"] for e in status["events"]
                      if e["type"] == "repair_plan_applied" and e["task_id"] == initial["id"]]
        assert failure_ids and repair_ids and min(failure_ids) < min(repair_ids), "No normal validation failure followed by repair"
        package = json.loads((workspace / "repair-package.json").read_text())
        failed_revision = package["repository_context"]["baseline_revision"]
        assert git(repo, "show", f"{failed_revision}:counter.txt") == "2\n", "Repair did not inspect the controlled bad commit"
        assert package["task"]["id"] == initial["id"], "Repair package belongs to another task"
        raw = json.loads((workspace / "repair-result.json").read_text())
        assert raw["status"] == "ok" and raw["result"]["decision"] == "repair", "No real repair decision"
        assert "counter.txt" in reads(raw["result"]["planning_context"]), "Repair omitted failed committed file"
        assert_tree(repo, base, changelog=False)
    else:
        assert len(history) >= 2 and history[0]["decision"] == "followup", "No follow-up assessment cycle"
        assert len(approved) >= 2, "Follow-up did not require separate approval"
        assert "CHANGELOG.md" in final_reads, "Assessor did not inspect changelog"
        assert_tree(repo, base, changelog=True)
    notified = any(e["type"] == "notification_sent" and e["payload"].get("type") == "project_completed"
                   for e in status["events"])
    if not notified:
        return None
    return {"status": "passed", "outcome": "repaired_and_accepted" if scenario == "repair" else "followup_and_accepted",
            "acceptance_rounds": len(history)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--approve-fixture", action="store_true")
    parser.add_argument("--scenario", choices=("all", "repair", "unmet"), default="all")
    parser.add_argument("--timeout", type=int, default=600, help="Total deadline in seconds")
    args = parser.parse_args()
    if args.timeout < 1:
        parser.error("timeout must be positive")
    for command in ("erl", "erlc", "git", "claude"):
        if not shutil.which(command):
            parser.error(f"Missing command: {command}")
    if not (ROOT / "_build/default/bin/loom-code").is_file() or not (ROOT / "_build/default/rel/loom_code/lib").is_dir():
        parser.error("Build first: rebar3 escriptize && rebar3 release")
    workspace = Path(tempfile.mkdtemp(prefix="loom-phase3-", dir="/tmp"))
    print(f"Phase 3 fixture evidence: {workspace}", flush=True)
    started = time.monotonic()
    results = {}
    try:
        for scenario in (("repair", "unmet") if args.scenario == "all" else (args.scenario,)):
            results[scenario] = scenario_run(scenario, workspace / scenario, args, started + args.timeout)
        result = {"status": "passed", "scenarios": results, "elapsed_seconds": time.monotonic() - started,
            "boundaries": {"initial_planning": "deterministic fixture graph",
                "failure": "deterministic bad counter commit followed by real validation failure",
                "repair": "real Claude with read-only repository MCP",
                "coding_after_injection": "real Claude", "review": "real Claude",
                "objective_assessment": "real Claude with read-only repository MCP",
                "approval": "explicit exact-fixture approvals; every follow-up separately checked"}}
        write_json(workspace / "result.json", result)
        print(f"PASS: Phase 3 controlled live fixtures. Evidence: {workspace}", flush=True)
    except BaseException as exc:
        write_json(workspace / "result.json", {"status": "failed", "error": str(exc), "scenarios": results,
                                              "elapsed_seconds": time.monotonic() - started})
        raise
    finally:
        print(f"Repository and logs retained at {workspace}", flush=True)


if __name__ == "__main__":
    try:
        main()
    except (Exception, KeyboardInterrupt) as exc:
        print(f"FAIL: {exc}", flush=True)
        if isinstance(exc, subprocess.CalledProcessError):
            print(exc.output, flush=True)
        raise SystemExit(1)
