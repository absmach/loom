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

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "_build/default/bin/loom"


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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true", help="Use real Claude workers (cloud generation)")
    parser.add_argument("--timeout", type=int, default=300)
    args = parser.parse_args()
    if not 1 <= args.timeout <= 600:
        parser.error("timeout must be between 1 and 600 seconds")
    workspace = Path(tempfile.mkdtemp(prefix="loom-mcp-", dir="/tmp"))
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
    ebins = [str(p) for p in (ROOT / "_build/default/rel/loom/lib").glob("*/ebin")]
    assert ebins and CLI.is_file(), "Build escript and release first"
    command(["erlc", "-o", str(workspace), str(ROOT / "scripts/loom_mcp_fixture.erl")],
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
            assert command(["git", "status", "--porcelain"], cwd=repo) == ""
            (workspace / "result.json").write_text(json.dumps({"status": "passed",
                "mode": "live-claude" if args.live else "stdio-and-opencode-discovery",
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
            sys.dont_write_bytecode = True
            from run_live_acceptance import stop_fixture_workers
            stop_fixture_workers(workspace)


if __name__ == "__main__":
    try:
        main()
    except (Exception, KeyboardInterrupt) as exc:
        print(f"FAIL: {exc}", flush=True)
        raise SystemExit(1)
