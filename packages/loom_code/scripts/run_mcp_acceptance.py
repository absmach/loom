#!/usr/bin/env python3
"""Test real MCP stdio/RPC, or opt into a live Claude communication workflow.

No models are downloaded and no global agent configuration is changed. The live
fixture answers only its exact test clarification after verifying Loom blocked it.
"""
import argparse
import json
import os
from pathlib import Path
import selectors
import signal
import socket
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[3]
CLI = ROOT / "_build/default/bin/loom-code"


def command(args, **kwargs):
    return subprocess.check_output(args, text=True, timeout=30, **kwargs).strip()


class Client:
    def __init__(self, env, token, workspace):
        self.stderr = (workspace / f"bridge-{time.time_ns()}.log").open("w")
        self.process = subprocess.Popen([str(CLI), "mcp"], env={**env, "LOOM_MCP_TOKEN": token},
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.stderr, text=True,
            bufsize=1, start_new_session=True)
        self.id = 0
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {},
            "clientInfo": {"name": "loom-fixture", "version": "1"}})
        self.send({"jsonrpc": "2.0", "method": "notifications/initialized"})

    def send(self, value):
        self.process.stdin.write(json.dumps(value) + "\n")
        self.process.stdin.flush()

    def request(self, method, params):
        self.id += 1
        self.send({"jsonrpc": "2.0", "id": self.id, "method": method, "params": params})
        if not self.selector.select(20):
            raise TimeoutError("MCP response timed out")
        response = json.loads(self.process.stdout.readline())
        assert response["id"] == self.id and "error" not in response, response
        return response["result"]

    def tool(self, name, args):
        result = self.request("tools/call", {"name": name, "arguments": args})
        assert not result["isError"], result
        return result["structuredContent"]

    def close(self):
        self.process.stdin.close()
        try:
            self.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(self.process.pid, signal.SIGKILL)
            self.process.wait()
        self.selector.close()
        self.stderr.close()


def wire(env, workspace, revision):
    scopes = json.loads((workspace / "scopes.json").read_text())
    clients = []
    try:
        a = Client(env, scopes["producer"], workspace); clients.append(a)
        b = Client(env, scopes["consumer"], workspace); clients.append(b)
        planner = Client(env, scopes["planning"], workspace); clients.append(planner)
        planning_tools = [t["name"] for t in planner.request("tools/list", {})["tools"]]
        assert set(planning_tools) == {"loom_list_files", "loom_read_file", "loom_search_repository"}
        assert "README.md" in planner.tool("loom_list_files", {})["files"]
        content = planner.tool("loom_read_file", {"path": "README.md"})
        assert content["baseline_revision"] == revision and "communication fixture" in content["content"]
        assert "README.md:1:" in planner.tool("loom_search_repository", {"query": "communication fixture"})["matches"]
        forbidden = planner.request("tools/call", {"name": "loom_publish_finding", "arguments": {}})
        assert forbidden["isError"]
        names = [t["name"] for t in a.request("tools/list", {})["tools"]]
        assert len(names) == 4 and "loom_read_context" in names
        finding = a.tool("loom_publish_finding", {"summary": "Interface uses version 1.",
            "source_revision": revision, "idempotency_key": "finding"})
        question = a.tool("loom_ask_question", {"question": "May dependent worker use interface version 1?",
            "blocking": True, "idempotency_key": "question"})
        listed = json.loads(command([str(CLI), "requests", "mcp-fixture"], env=env))
        assert any(i["id"] == question["id"] and i["status"] == "pending" for i in listed)
        answer = "Yes, use interface version 1."
        command([str(CLI), "answer", question["id"], answer], env=env)
        context = b.tool("loom_read_context", {})
        assert any(i["id"] == finding["id"] for i in context["items"])
        assert any(i["id"] == question["id"] and i["answer"] == answer for i in context["items"])
        denied = b.request("tools/call", {"name": "loom_read_context", "arguments": {"project_id": "other"}})
        assert denied["isError"]
        (workspace / "wire-result.json").write_text(json.dumps(context, indent=2))
        # Real OpenCode discovery, without generation or downloads.
        config = {"mcp": {"loom": {"type": "local", "command": [str(CLI), "mcp"],
                  "enabled": True, "timeout": 15000}}}
        output = command(["opencode", "mcp", "list"], cwd=workspace, env={**env,
            "LOOM_MCP_TOKEN": scopes["consumer"], "OPENCODE_CONFIG_CONTENT": json.dumps(config),
            "XDG_CONFIG_HOME": str(workspace / "xdg"), "OPENCODE_DISABLE_DEFAULT_PLUGINS": "true"})
        (workspace / "opencode-discovery.log").write_text(output)
        assert "connected" in output.lower() and "loom" in output.lower(), output
    finally:
        for client in clients:
            client.close()


def live(env, workspace, deadline):
    answered = False
    while time.monotonic() < deadline:
        status = json.loads((workspace / "snapshot.json").read_text())
        tasks = {t["id"]: t for t in status["tasks"]}
        if any(t["status"] in ("failed", "escalated_for_human_review") for t in tasks.values()):
            raise RuntimeError("Communication task failed; inspect worker logs and snapshot")
        producer = tasks.get("producer", {})
        if producer.get("status") == "waiting_for_context" and not answered:
            requests = json.loads(command([str(CLI), "requests", "mcp-fixture"], env=env))
            pending = [r for r in requests if r["status"] == "pending"]
            assert len(pending) == 1 and pending[0]["task_id"] == "producer"
            assert pending[0]["data"]["question"] == "May dependent worker use interface version 1?"
            assert not status["capacity"]["active"]
            (workspace / "blocked.json").write_text(json.dumps(status, indent=2))
            command([str(CLI), "answer", pending[0]["id"], "Yes, use interface version 1."], env=env)
            answered = True
            print("Blocking question answered through Loom CLI; waiting for resumed and dependent workers.", flush=True)
        if status["project"]["status"] == "completed":
            assert answered
            executions = status["executions"]
            assert len([e for e in executions if e["task_id"] == "producer"]) == 2
            assert len([e for e in executions if e["task_id"] == "consumer"]) == 1
            assert all(e["status"] == "completed" for e in executions)
            consumer_reads = [e for e in status["events"] if e["type"] == "context_read" and e["task_id"] == "consumer"]
            assert consumer_reads and len(consumer_reads[0]["payload"]["item_ids"]) >= 2
            return
        time.sleep(0.5)
    raise TimeoutError("Live MCP acceptance deadline exceeded")


def opencode_model(env, workspace, model, deadline):
    """Require native model calls and matching Loom audit records after wire setup."""
    while time.monotonic() < deadline:
        before = json.loads((workspace / "snapshot.json").read_text())
        if any(e["type"] == "context_read" and e["task_id"] == "consumer" for e in before["events"]):
            break
        time.sleep(0.1)
    else:
        raise TimeoutError("Wire evidence did not reach the snapshot")
    event_cursor = max(e["id"] for e in before["events"])
    token = json.loads((workspace / "scopes.json").read_text())["consumer"]
    config = json.loads(env.get("OPENCODE_CONFIG_CONTENT", "{}"))
    config.setdefault("mcp", {})["loom"] = {"type": "local", "command": [str(CLI), "mcp"],
                                           "enabled": True, "timeout": 15000}
    config.setdefault("agent", {})["loom-mcp-fixture"] = {
        "mode": "primary", "model": model, "temperature": 0, "steps": 6,
        "prompt": "Use the Loom MCP tools to read shared context and publish the requested acknowledgement. "
                  "Use one tool call at a time. Use the baseline revision returned by Loom. "
                  "Do not edit files or run shell commands. Finish after publishing successfully.",
        "permission": {"*": "deny", "loom_loom_read_context": "allow", "loom_loom_publish_finding": "allow"}}
    task = ("Read Loom context and find the predecessor finding and resolved operator question about interface version 1. "
            "Then publish a finding with summary exactly 'Confirmed interface version 1.' "
            "and idempotency_key 'opencode-ack', using the baseline_revision you read. Finish.")
    with (workspace / "opencode-generation.log").open("w") as log:
        process = subprocess.Popen(["opencode", "run", "--format", "json", "--model", model,
            "--agent", "loom-mcp-fixture"], cwd=workspace, env={**env, "LOOM_MCP_TOKEN": token,
            "OPENCODE_CONFIG_CONTENT": json.dumps(config)}, stdin=subprocess.PIPE,
            stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            process.communicate(task.encode(), timeout=max(0.1, deadline - time.monotonic()))
            assert process.returncode == 0, "OpenCode generation failed"
        finally:
            from check_phi4_request import stop_process
            stop_process(process)
    events = []
    for line in (workspace / "opencode-generation.log").read_text().splitlines():
        try: events.append(json.loads(line))
        except json.JSONDecodeError: pass
    parts = [e["part"] for e in events if e.get("type") == "tool_use"]
    completed = {p["tool"] for p in parts if p.get("state", {}).get("status") == "completed"}
    assert {"loom_loom_read_context", "loom_loom_publish_finding"} <= completed, parts
    assert not any(e.get("type") == "error" for e in events), events
    assert not any(p.get("state", {}).get("status") == "error" for p in parts), parts
    seed = next(i for i in json.loads((workspace / "wire-result.json").read_text())["items"] if i["kind"] == "finding")
    while time.monotonic() < deadline:
        status = json.loads((workspace / "snapshot.json").read_text())
        fresh = [e for e in status["events"] if e["id"] > event_cursor and e["task_id"] == "consumer"]
        reads = [e for e in fresh if e["type"] == "context_read" and seed["id"] in e["payload"]["item_ids"]]
        publications = [e for e in fresh if e["type"] == "context_recorded" and e["payload"]["kind"] == "finding"
                        and e["payload"]["data"]["summary"] == "Confirmed interface version 1."]
        if reads and publications:
            assert min(e["id"] for e in reads) < publications[0]["id"], "Published before reading"
            assert publications[0]["payload"]["data"]["source_revision"] == env["LOOM_MCP_REVISION"]
            (workspace / "opencode-evidence.json").write_text(json.dumps({"reads": reads, "publications": publications}, indent=2))
            return
        time.sleep(0.1)
    raise TimeoutError("Model calls did not produce the required Loom records")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true", help="Use real Claude workers (cloud generation)")
    parser.add_argument("--timeout", type=int, default=300)
    parser.add_argument("--opencode-model", help="Run real OpenCode MCP calls using an already configured provider/model")
    parser.add_argument("--workspace-parent", type=Path, default=Path("/tmp"), help=argparse.SUPPRESS)
    args = parser.parse_args()
    if not 1 <= args.timeout <= 600:
        parser.error("timeout must be between 1 and 600 seconds")
    if args.live and args.opencode_model:
        parser.error("Choose either live Claude or an OpenCode model")
    workspace = Path(tempfile.mkdtemp(prefix="loom-mcp-", dir=args.workspace_parent))
    os.chmod(workspace, 0o700)
    print(f"MCP acceptance evidence: {workspace}", flush=True)
    repo = workspace / "repo"; repo.mkdir()
    command(["git", "init", "-b", "main", str(repo)])
    command(["git", "config", "user.name", "Loom fixture"], cwd=repo)
    command(["git", "config", "user.email", "fixture@example.invalid"], cwd=repo)
    (repo / "README.md").write_text("MCP communication fixture. No coding changes required.\n")
    command(["git", "add", "."], cwd=repo)
    command(["git", "commit", "-m", "Initialize MCP fixture"], cwd=repo)
    revision = command(["git", "rev-parse", "HEAD"], cwd=repo)
    env = {**os.environ, "ERL_FLAGS": "+S 2:2", "LOOM_MCP_WORKSPACE": str(workspace),
        "LOOM_MCP_REPO": str(repo), "LOOM_MCP_CLI": str(CLI), "LOOM_MCP_REVISION": revision,
        "LOOM_MCP_LIVE": "1" if args.live else "0", "LOOM_COOKIE": "mcp_" + workspace.name.replace("-", "_"),
        "LOOM_APPROVED_BY": "fixture-operator"}
    node = f"loom_mcp_{os.getpid()}"
    env["LOOM_NODE"] = node + "@" + socket.gethostname().split(".")[0]
    ebins = [str(p) for p in (ROOT / "_build/default/rel/loom_code/lib").glob("*/ebin")]
    assert ebins and CLI.is_file(), "Build escript and release first"
    command(["erlc", "-o", str(workspace), str(ROOT / "packages/loom_code/scripts/loom_mcp_fixture.erl")],
            env={**env, "ERL_LIBS": str(ROOT / "_build/default/lib")})
    started = time.monotonic(); deadline = started + args.timeout
    with (workspace / "loom.log").open("w") as log:
        process = subprocess.Popen(["erl", "+S", "2:2", "-noshell", "-sname", node,
            "-setcookie", env["LOOM_COOKIE"], "-pa", *ebins, str(workspace),
            "-s", "loom_mcp_fixture", "start"], env=env, cwd=workspace,
            stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            while not (workspace / "snapshot.json").exists():
                if process.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError("Fixture startup failed; inspect loom.log")
                time.sleep(0.2)
            live(env, workspace, deadline) if args.live else wire(env, workspace, revision)
            if args.opencode_model:
                opencode_model(env, workspace, args.opencode_model, deadline)
            assert command(["git", "status", "--porcelain"], cwd=repo) == ""
            (workspace / "result.json").write_text(json.dumps({"status": "passed",
                "mode": "live-opencode" if args.opencode_model else "live-claude" if args.live else "stdio-and-opencode-discovery",
                "model": args.opencode_model,
                "elapsed_seconds": round(time.monotonic() - started, 2)}, indent=2))
            print("PASS: MCP communication checks completed.", flush=True)
        finally:
            try: os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError: pass
            try: process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL); process.wait()
            (workspace / "scopes.json").unlink(missing_ok=True)
            # Reuse the bounded fixture descendant cleanup, including coding CLI children.
            from run_live_acceptance import stop_fixture_workers
            stop_fixture_workers(workspace)


if __name__ == "__main__":
    try:
        main()
    except (Exception, KeyboardInterrupt) as exc:
        print(f"FAIL: {exc}", flush=True)
        raise SystemExit(1)
