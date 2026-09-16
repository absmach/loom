#!/usr/bin/env python3
"""Compare installed tiny models through native OpenCode tools in bounded Linux scopes.

One invocation tests one model and one disposable read/coding task. No downloads,
cloud planning, Loom merge, or global configuration changes. Evidence stays in /tmp.
"""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import http.client
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

sys.dont_write_bytecode = True
from check_phi4_request import isolated_env, stop_process
from run_phi4_acceptance import ROOT, opencode_config
from run_live_acceptance import check_fixture, stop_fixture_workers

MODELS = ("qwen2.5-coder:0.5b", "qwen2.5-coder:1.5b", "qwen3:4b", "qwen3.5:4b",
          "qwen3.5:2b-q4_K_M", "qwen3.5:0.8b", "phi4-mini")
PARAMETERS = {"num_ctx": 4096, "num_batch": 64, "num_thread": 1,
              "num_predict": 512, "num_gpu": 0, "temperature": 0}
PHI_CALL_SCHEMA = {
    "type": "array", "minItems": 0, "maxItems": 1,
    "items": {"type": "object", "required": ["name", "arguments"], "additionalProperties": False,
              "properties": {"name": {"type": "string", "const": "bash"},
                             "arguments": {"type": "object", "required": ["command"],
                                           "additionalProperties": False,
                                           "properties": {"command": {"type": "string"},
                                                          "timeout": {"type": "integer", "minimum": 1},
                                                          "workdir": {"type": "string"}}}}}}
PROMPT = ("You are a coding assistant. Use the bash tool to complete the user's task. "
          "Use relative paths and keep the current Git branch. "
          "Use printf to write files without interactive input. "
          "Run one command at a time and use its result before continuing.")


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2))


def load_model(url, model, parameters, workspace, timeout):
    # Ollama treats an empty generate prompt as load-only. Check admission once
    # before OpenCode starts, so a rejected load cannot enter its retry loop.
    body = {"model": model, "prompt": "", "stream": False, "options": parameters}
    write_json(workspace / "model-load-request.json", body)
    request = urllib.request.Request(url + "/api/generate", data=json.dumps(body).encode(),
                                     headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            result = json.load(response)
    except urllib.error.HTTPError as exc:
        detail = exc.read(65536).decode(errors="replace")
        write_json(workspace / "model-load-response.json", {"status": exc.code, "error": detail})
        raise RuntimeError(f"Private model load failed (HTTP {exc.code}): {detail}") from exc
    write_json(workspace / "model-load-response.json", result)
    if (not result.get("done") or result.get("done_reason") != "load" or
            result.get("response") or result.get("eval_count", 0)):
        raise RuntimeError("Private model did not return the expected load-only response")
    return result


def prepare_store(source, destination, model):
    name, tag = (model.split(":", 1) if ":" in model else (model, "latest"))
    relative = Path("manifests/registry.ollama.ai/library") / name / tag
    manifest = json.loads((source / relative).read_text())
    model_bytes = sum(layer["size"] for layer in manifest["layers"]
                      if layer["mediaType"] == "application/vnd.ollama.image.model")
    if not 0 < model_bytes <= 4 * 1024**3:
        raise ValueError("Selected model exceeds the bounded installed-weight constraint")
    blobs = [manifest["config"], *manifest["layers"]]
    for blob in blobs:
        if not re.fullmatch(r"sha256:[0-9a-f]{64}", blob["digest"]):
            raise ValueError("Unexpected installed blob digest")
        path = source / "blobs" / blob["digest"].replace(":", "-")
        if not path.is_file() or path.stat().st_size != blob["size"]:
            raise ValueError(f"Missing or wrong-sized installed blob: {path}")
    (destination / relative).parent.mkdir(parents=True)
    shutil.copyfile(source / relative, destination / relative)
    (destination / "blobs").mkdir()
    for blob in blobs:
        name = blob["digest"].replace(":", "-")
        (destination / "blobs" / name).symlink_to((source / "blobs" / name).resolve())
    return manifest


def cgroup_state():
    line = next(line for line in Path("/proc/self/cgroup").read_text().splitlines()
                if line.startswith("0::"))
    directory = Path("/sys/fs/cgroup") / line[3:].lstrip("/")
    state = {"path": str(directory)}
    for name in ("memory.max", "memory.swap.max", "memory.peak", "cpu.max"):
        state[name] = (directory / name).read_text().strip()
    state["memory.events"] = {key: int(value) for key, value in
                              (line.split() for line in (directory / "memory.events").read_text().splitlines())}
    return state


def capture_proxy(workspace, port, records):
    lock = threading.Lock()

    class Proxy(BaseHTTPRequestHandler):
        def do_GET(self):
            self.forward()

        def do_POST(self):
            self.forward()

        def forward(self):
            length = int(self.headers.get("Content-Length", "0"))
            if length > 2 * 1024 * 1024:
                self.send_error(413)
                return
            body = self.rfile.read(length)
            with lock:
                index = len(records) + 1
                record = {"index": index, "started_at": time.time(), "method": self.command,
                          "path": self.path, "body": json.loads(body) if body else None}
                records.append(record)
                write_json(workspace / f"request-{index}.json", record)
            # The first turn has no tool-call history to translate. Ask Ollama
            # to expose its rendered prompt without generating any extra tokens.
            if index == 1 and self.path == "/v1/chat/completions":
                request = record["body"]
                diagnostic = {"model": request["model"], "messages": request["messages"],
                              "tools": request.get("tools", []), "stream": False,
                              "_debug_render_only": True}
                if request.get("reasoning_effort") == "none":
                    diagnostic["think"] = False
                try:
                    debug_request = urllib.request.Request(f"http://127.0.0.1:{port}/api/chat",
                        data=json.dumps(diagnostic).encode(), headers={"Content-Type": "application/json"})
                    with urllib.request.urlopen(debug_request, timeout=300) as response:
                        write_json(workspace / "rendered-prompt.json", json.load(response))
                except Exception as exc:
                    record["render_diagnostic_error"] = str(exc)
            connection = http.client.HTTPConnection("127.0.0.1", port, timeout=300)
            try:
                headers = {key: value for key, value in self.headers.items()
                           if key.lower() not in ("host", "connection", "content-length")}
                connection.request(self.command, self.path, body=body, headers=headers)
                response = connection.getresponse()
                record["response_status"] = response.status
                record["response_headers"] = dict(response.getheaders())
                self.send_response(response.status)
                for key, value in response.getheaders():
                    if key.lower() not in ("transfer-encoding", "connection"):
                        self.send_header(key, value)
                self.end_headers()
                chunks = []
                with (workspace / f"response-{index}.body").open("wb") as output:
                    while chunk := response.read1(65536):
                        chunks.append({"at": time.time(), "bytes": len(chunk)})
                        output.write(chunk)
                        output.flush()
                        self.wfile.write(chunk)
                        self.wfile.flush()
                record["chunks"] = chunks
            except Exception as exc:
                record["error"] = str(exc)
            finally:
                connection.close()
                record["finished_at"] = time.time()
                write_json(workspace / f"request-{index}.json", record)

        def log_message(self, *_args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Proxy)
    server.daemon_threads = True
    return server


def inspect_output(workspace, repo, base, task, returncode, records):
    events = []
    for line in (workspace / "opencode.log").read_text().splitlines():
        try:
            events.append(json.loads(line))
        except json.JSONDecodeError:
            pass
    tool_parts = [event["part"] for event in events if event.get("type") == "tool_use"]
    completed = [part for part in tool_parts if part.get("tool") == "bash"
                 and part.get("state", {}).get("status") == "completed"
                 and part.get("state", {}).get("metadata", {}).get("exit") == 0]
    tool_failures = [part for part in tool_parts if part.get("state", {}).get("status") == "error"]
    tool_failures += [part for part in tool_parts if part.get("tool") == "bash"
                     and part.get("state", {}).get("status") == "completed"
                     and part.get("state", {}).get("metadata", {}).get("exit") not in (None, 0)]
    runtime_errors = [event for event in events if event.get("type") == "error"]
    errors = list(runtime_errors)
    reasons = [event.get("part", {}).get("reason") for event in events
               if event.get("type") == "step_finish"]
    chat = [record for record in records if record["path"] == "/v1/chat/completions"]
    checks = {"process_exit_zero": returncode == 0, "native_bash_completed": bool(completed),
              "no_runtime_errors": not runtime_errors,
              "normal_completion": bool(reasons) and reasons[-1] == "stop",
              "no_generation_truncation": "length" not in reasons,
              "chat_request_captured": bool(chat),
              "deterministic_requests": bool(chat) and all(
                  request["body"].get("temperature") == 0 and request["body"].get("max_tokens") == 512
                  for request in chat)}
    branch = subprocess.run(["git", "symbolic-ref", "--quiet", "--short", "HEAD"],
                            cwd=repo, capture_output=True, text=True, timeout=3)
    checks["original_branch_preserved"] = branch.returncode == 0 and branch.stdout.strip() == "main"
    if task == "mcp":
        checks.pop("native_bash_completed")
        checks["no_tool_errors"] = not tool_failures
        checks["mcp_records_verified"] = json.loads((workspace / "mcp-result.json").read_text()).get("status") == "passed"
        tools = {p["tool"] for p in tool_parts if p.get("state", {}).get("status") == "completed"}
        checks["native_mcp_read_and_publish"] = {"loom_loom_read_context", "loom_loom_publish_finding"} <= tools
        checks["repository_unchanged"] = (subprocess.check_output(
            ["git", "status", "--porcelain"], cwd=repo, text=True, timeout=3).strip() == "" and
            subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True, timeout=3).strip() == base)
    elif task == "read":
        checks["no_tool_errors"] = not tool_failures
        reads = [part for part in completed
                 if part["state"].get("input", {}).get("command", "").strip() == "cat counter.txt"
                 and part["state"].get("metadata", {}).get(
                     "output", part["state"].get("output", "")).strip() == "0"]
        text = "\n".join(event.get("part", {}).get("text", "") for event in events
                         if event.get("type") == "text")
        checks["read_counter_zero"] = bool(reads)
        checks["reported_zero"] = bool(re.search(r"(?<!\d)0(?!\d)", text))
        checks["repository_unchanged"] = (subprocess.check_output(
            ["git", "status", "--porcelain"], cwd=repo, text=True, timeout=3).strip() == "" and
            subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True, timeout=3).strip() == base)
    else:
        # A coding worker may repair an edit after a failed verification. Its
        # final committed files and a successful native verifier decide success;
        # earlier tool failures remain available below for diagnosis.
        try:
            check_fixture(repo, base)
            subprocess.run(["sh", "verify.sh"], cwd=repo, check=True, timeout=3,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            checks["committed_fixture_and_verification"] = True
        except (AssertionError, subprocess.SubprocessError) as exc:
            checks["committed_fixture_and_verification"] = False
            errors.append({"fixture_error": str(exc)})
        checks["worker_ran_verification"] = any(
            part["state"].get("input", {}).get("command", "").strip() in
            ("sh verify.sh", "/bin/sh verify.sh")
            for part in completed)
    return {"checks": checks, "errors": errors, "tool_failures": tool_failures,
            "tool_calls": tool_parts,
            "finish_reasons": reasons, "request_count": len(chat),
            "request_summaries": [{"index": row["index"], **{key: row["body"].get(key)
                for key in ("model", "temperature", "max_tokens")},
                "tools": [tool.get("function", {}).get("name") for tool in row["body"].get("tools", [])]}
                for row in chat]}


def run_bounded(args):
    started = time.monotonic()
    workspace = Path(tempfile.mkdtemp(prefix="loom-small-", dir="/tmp"))
    print(f"Small-model evidence: {workspace}", flush=True)
    report = {"status": "failed", "input_model": args.model, "task": args.task,
              "timeout_seconds": args.timeout, "evidence_directory": str(workspace)}
    processes, logs, records = [], [], []
    proxy = thread = None

    def interrupted(_signum, _frame):
        raise TimeoutError("Whole-run deadline or termination signal")

    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGALRM, interrupted)
    signal.setitimer(signal.ITIMER_REAL, args.timeout)
    try:
        state = cgroup_state()
        memory_limit = 16 * 1024**3
        quota, period = state["cpu.max"].split()
        if (state["memory.max"] == "max" or int(state["memory.max"]) > memory_limit or
                state["memory.swap.max"] != "0" or quota == "max" or int(quota) > args.threads * int(period)):
            raise RuntimeError("Required memory, no-swap, and CPU cgroup limits are absent")
        report["cgroup_before"] = state
        cpus, cores = [], set()
        for cpu in sorted(os.sched_getaffinity(0)):
            topology = Path(f"/sys/devices/system/cpu/cpu{cpu}/topology")
            core = ((topology / "physical_package_id").read_text(),
                    (topology / "core_id").read_text())
            if core not in cores:
                cpus.append(cpu)
                cores.add(core)
            if len(cpus) == args.threads:
                break
        os.sched_setaffinity(0, cpus)
        os.nice(10)
        report["cpus"] = cpus
        report["nice"] = os.getpriority(os.PRIO_PROCESS, 0)
        manifest = prepare_store(args.models_dir, workspace / "models", args.model)
        parameters = dict(PARAMETERS)
        parameters.update({"num_thread": len(cpus), "num_ctx": args.context, "num_batch": args.batch})
        if args.model == "phi4-mini":
            parameters["stop"] = ["<|end|>", "<|user|>", "<|system|>"]
        profile = "loom-small-" + args.model.replace(":", "-").replace(".", "-")
        report.update({"profile_model": profile, "source_manifest": manifest, "parameters": parameters,
                       "model_blob_bytes": sum(layer["size"] for layer in manifest["layers"]
                                               if layer["mediaType"] == "application/vnd.ollama.image.model")})
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        proxy = capture_proxy(workspace, port, records)
        config = opencode_config(f"http://127.0.0.1:{proxy.server_port}")
        model = f"ollama/{profile}"
        config["model"] = config["small_model"] = model
        agent = config["agent"]["loom-fixture"]
        agent.update({"model": model, "steps": 12, "prompt": PROMPT})
        # This profile only runs our disposable fixture with an isolated home.
        # Shell spellings and wrappers must not turn a coding test into an
        # unrelated headless permission test. Other tools remain disabled.
        agent["permission"] = {"*": "deny", "bash": "allow"}
        if args.tool_format_hint:
            call = '{"name":"bash","arguments":{"command":"pwd"}}'
            example = (f'```json\n{call}\n```' if args.fenced_tool_calls else
                       call if args.bare_tool_calls else f'[{call}]' if args.model == "phi4-mini"
                       else f'<tool_call>{call}</tool_call>')
            agent["prompt"] += (" A native tool call must have exactly this format: " + example +
                                " . Replace pwd with the needed command. Do not add prose before a call.")
        report["tool_format_hint"] = args.tool_format_hint
        report["bare_tool_calls"] = args.bare_tool_calls
        report["fenced_tool_calls"] = args.fenced_tool_calls
        report["constrained_tools"] = args.constrained_tools
        provider = config["provider"]["ollama"]
        provider.update({"name": "Private bounded installed model", "models": {
            profile: {"name": args.model, "temperature": True,
                      "limit": {"context": args.context, "output": 512}}}})
        if args.model == "qwen3:4b" or args.model.startswith("qwen3.5:"):
            provider["models"][profile]["options"] = {"reasoningEffort": "none"}
        if args.constrained_tools:
            provider["models"][profile]["options"] = {"response_format": {
                "type": "json_schema", "json_schema": {
                    "name": "native_bash_turn", "strict": True, "schema": PHI_CALL_SCHEMA}}}
            agent["prompt"] += (" Return a JSON array containing one bash call. "
                                "When the task is complete, return the empty array [].")
        config_path = workspace / "opencode.json"
        write_json(config_path, config)
        env = isolated_env(workspace, config_path)
        env.update({"OLLAMA_HOST": f"127.0.0.1:{port}", "OLLAMA_MODELS": str(workspace / "models"),
                    "OLLAMA_KEEP_ALIVE": "30s", "OLLAMA_MAX_LOADED_MODELS": "1",
                    "OLLAMA_MAX_QUEUE": "1", "OLLAMA_NUM_PARALLEL": "1", "OLLAMA_NO_CLOUD": "1",
                    "OLLAMA_NOPRUNE": "1", "OLLAMA_FLASH_ATTENTION": "1", "OLLAMA_KV_CACHE_TYPE": "q8_0"})
        repo = workspace / "repo"
        repo.mkdir()
        def git(*argv):
            return subprocess.check_output(["git", *argv], cwd=repo, env=env, text=True,
                                           stderr=subprocess.STDOUT, timeout=3).strip()
        git("init", "--quiet", "-b", "main")
        git("config", "user.name", "Loom local fixture")
        git("config", "user.email", "loom-fixture@example.invalid")
        (repo / "counter.txt").write_text("0\n")
        (repo / "verify.sh").write_text('#!/bin/sh\nset -eu\ntest "$(cat counter.txt)" = "1"\ntest "$(cat CHANGELOG.md)" = "Counter initialized to 1."\n')
        git("add", ".")
        git("commit", "--quiet", "-m", "Initial fixture")
        base = git("rev-parse", "HEAD")
        report["base_revision"] = base
        report["opencode_version"] = subprocess.check_output(["opencode", "--version"], env=env,
                                                            text=True, timeout=3).strip()
        def launch(argv, name, input_text=None):
            log = (workspace / name).open("w")
            logs.append(log)
            process = subprocess.Popen(argv, cwd=repo, env=env,
                                       stdin=subprocess.PIPE if input_text is not None else subprocess.DEVNULL,
                                       stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
            processes.append(process)
            if input_text is not None:
                process.stdin.write(input_text.encode())
                process.stdin.close()
            return process
        ollama = launch(["ollama", "serve"], "ollama.log")
        url = f"http://127.0.0.1:{port}"
        while True:
            if ollama.poll() is not None:
                raise RuntimeError("Private Ollama exited during startup")
            try:
                with urllib.request.urlopen(url + "/api/tags", timeout=0.5):
                    break
            except OSError:
                time.sleep(0.1)
        create = {"model": profile, "from": args.model, "parameters": parameters, "stream": False}
        if args.model == "phi4-mini":
            create["template"] = (ROOT / "packages/loom_code/scripts/phi4_tools.gotmpl").read_text()
        elif args.model.startswith("qwen3.5:"):
            # Preserve Ollama's built-in qwen3.5 renderer and parser.
            report["tool_template_json_fix"] = False
        else:
            # Ollama 0.21 renders ToolFunction with Go's struct formatting.
            # Explicit JSON encoding keeps the installed template's protocol
            # while repairing its malformed function definitions privately.
            layer = next(layer for layer in manifest["layers"]
                         if layer["mediaType"] == "application/vnd.ollama.image.template")
            template = (args.models_dir / "blobs" / layer["digest"].replace(":", "-")).read_text()
            create["template"] = (template.replace("{{ .Function }}", "{{ json .Function }}")
                                  .replace("{{ .Function.Arguments }}", "{{ json .Function.Arguments }}"))
            report["tool_template_json_fix"] = create["template"] != template
            create["template"] = create["template"].replace(
                "within <tool_call></tool_call> with NO other text. Do not include any backticks or ```json.",
                "within <tool_call></tool_call> XML tags:")
            # Assistant prose and tool calls can coexist in one message.
            create["template"] = create["template"].replace(
                "{{- else if .ToolCalls }}", "{{- end }}{{- if .ToolCalls }}")
            if args.model == "qwen3:4b":
                create["template"] = create["template"].replace(
                    "<think>\n{{ end }}", "<think>\n{{ if and $.IsThinkSet (not $.Think) }}\n</think>\n\n{{ end }}{{ end }}")
            if args.bare_tool_calls:
                create["template"] = (create["template"]
                    .replace("within <tool_call></tool_call> XML tags:", "as a plain JSON object:")
                    .replace("<tool_call>", "").replace("</tool_call>", "")
                    .replace("Do not include any backticks or ```json.", "Do not write prose or Markdown."))
            elif args.fenced_tool_calls:
                create["template"] = (create["template"]
                    .replace("within <tool_call></tool_call> XML tags:", "inside a JSON code fence:")
                    .replace("Do not include any backticks or ```json.", "The JSON fence is the tool invocation, not documentation.")
                    .replace("<tool_call>", "```json").replace("</tool_call>", "```"))
        write_json(workspace / "create-profile.json", create)
        request = urllib.request.Request(url + "/api/create", data=json.dumps(create).encode(),
                                         headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=10) as response:
            if json.load(response).get("status") != "success":
                raise RuntimeError("Private installed-model profile creation failed")
        request = urllib.request.Request(url + "/api/show", data=json.dumps({"model": profile}).encode(),
                                         headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=3) as response:
            effective = json.load(response)
            write_json(workspace / "effective-profile.json", effective)
        report["weight_identity"] = {key: value for key, value in effective.get("model_info", {}).items()
                                     if key.startswith("general.")}
        if (args.model == "qwen3:4b" and
                report["weight_identity"].get("general.finetune") == "Thinking"):
            raise RuntimeError("Installed qwen3:4b contains a thinking-only checkpoint; "
                               "it cannot use this disabled-thinking profile. Use qwen3.5:4b instead.")
        report["model_load"] = load_model(url, profile, parameters, workspace,
            timeout=max(0.1, args.timeout - (time.monotonic() - started)))
        thread = threading.Thread(target=proxy.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        thread.start()
        task = ("Read counter.txt using the native bash tool with command cat counter.txt. Report its value. Do not edit files."
                if args.task == "read" else
                'Set counter.txt to the digit 1 followed by a newline.\n'
                'Set CHANGELOG.md to "Counter initialized to 1." followed by a newline.\n'
                "Run sh verify.sh successfully.\n"
                "Git add and commit both changed files on the current branch.")
        if args.task == "mcp":
            worker = launch([sys.executable, str(ROOT / "packages/loom_code/scripts/run_mcp_acceptance.py"),
                "--opencode-model", model, "--workspace-parent", str(workspace),
                "--timeout", str(max(1, int(args.timeout - (time.monotonic() - started))))], "mcp-run.log")
        else:
            worker = launch(["opencode", "run", "--format", "json", "--model", model,
                             "--agent", "loom-fixture"], "opencode.log", input_text=task)
        report["opencode_exit_code"] = worker.wait(timeout=max(0.1, args.timeout - (time.monotonic() - started)))
        if args.task == "mcp":
            fixture = next(workspace.glob("loom-mcp-*"))
            shutil.copyfile(fixture / "opencode-generation.log", workspace / "opencode.log")
            if (fixture / "result.json").exists():
                shutil.copyfile(fixture / "result.json", workspace / "mcp-result.json")
            else:
                write_json(workspace / "mcp-result.json", {"status": "failed"})
        report.update(inspect_output(workspace, repo, base, args.task, worker.returncode, records))
        report["status"] = "passed" if all(report["checks"].values()) else "failed"
    except (Exception, KeyboardInterrupt) as exc:
        report["error"] = str(exc) or type(exc).__name__
        if isinstance(exc, (TimeoutError, subprocess.TimeoutExpired)):
            report["status"] = "timed_out"
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        for process in reversed(processes):
            try:
                stop_process(process)
            except (OSError, subprocess.SubprocessError):
                pass
        stop_fixture_workers(workspace)
        for scope_file in workspace.glob("loom-mcp-*/scopes.json"):
            scope_file.unlink(missing_ok=True)
        if proxy is not None:
            if thread is not None:
                proxy.shutdown()
                thread.join(timeout=2)
            proxy.server_close()
        for log in logs:
            log.close()
        # OpenCode installs ~62 MiB of dependencies per isolated invocation.
        # /tmp may be tmpfs; release these regenerable caches after its exit.
        shutil.rmtree(workspace / "xdg-config", ignore_errors=True)
        write_json(workspace / "requests.json", records)
        if "checks" not in report and (workspace / "opencode.log").exists():
            try:
                report.update(inspect_output(workspace, repo, base, args.task,
                                             worker.returncode, records))
            except Exception as exc:
                report["partial_inspection_error"] = str(exc)
        try:
            report["cgroup_after"] = cgroup_state()
        except OSError:
            pass
        report["elapsed_seconds"] = round(time.monotonic() - started, 2)
        write_json(workspace / "result.json", report)
        print(json.dumps(report, indent=2), flush=True)
    return 0 if report["status"] == "passed" else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", choices=MODELS, required=True)
    parser.add_argument("--task", choices=("read", "coding", "mcp"), required=True)
    parser.add_argument("--tool-format-hint", action="store_true",
                        help="Include an explicit native call example for the selected model template")
    parser.add_argument("--constrained-tools", action="store_true",
                        help="Constrain Phi coding turns to its native single-call JSON array; [] finishes")
    parser.add_argument("--bare-tool-calls", action="store_true",
                        help="Use bare JSON Qwen tool history/parser instead of XML wrappers")
    parser.add_argument("--fenced-tool-calls", action="store_true",
                        help="Treat Qwen JSON code fences as native tool calls in this private diagnostic profile")
    parser.add_argument("--timeout", type=int, default=60, help="Whole-run seconds, 1–300 (default: 60)")
    parser.add_argument("--threads", type=int, choices=(1, 2), default=1,
                        help="Pinned CPU cores and inference threads (default: 1, maximum: 2)")
    parser.add_argument("--context", type=int, choices=(1024, 2048, 4096), default=4096,
                        help="Model and OpenCode context tokens (default: 4096)")
    parser.add_argument("--batch", type=int, choices=(1, 16, 64), default=64,
                        help="Prompt processing batch size (default: 64)")
    parser.add_argument("--models-dir", type=Path, default=Path(
        os.environ.get("OLLAMA_MODELS", str(Path.home() / ".ollama/models"))))
    parser.add_argument("--in-scope", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if not 1 <= args.timeout <= 300:
        parser.error("timeout must be between 1 and 300 seconds")
    if args.constrained_tools and (args.model != "phi4-mini" or args.task != "coding"):
        parser.error("Constrained native arrays currently apply only to Phi coding tasks")
    if args.bare_tool_calls and args.fenced_tool_calls:
        parser.error("Choose one Qwen tool format")
    if (args.bare_tool_calls or args.fenced_tool_calls) and args.model == "phi4-mini":
        parser.error("Alternate tool formats apply only to Qwen; Phi uses the JSON-array template")
    if args.model.startswith("qwen3.5:") and (args.bare_tool_calls or args.fenced_tool_calls or args.tool_format_hint):
        parser.error("Qwen3.5 uses its built-in native renderer and parser")
    if sys.platform != "linux":
        parser.error("Linux with a systemd user session is required")
    for command in ("systemd-run", "ollama", "opencode", "git"):
        if not shutil.which(command):
            parser.error(f"Missing installed command: {command}")
    if args.task == "mcp":
        for command in ("erl", "erlc"):
            if not shutil.which(command):
                parser.error(f"Missing installed command: {command}")
        if not (ROOT / "_build/default/bin/loom-code").is_file() or not (ROOT / "_build/default/rel/loom_code/lib").is_dir():
            parser.error("Build the Loom escript and release before loading a model for MCP checks")
    args.models_dir = args.models_dir.resolve()
    if args.in_scope:
        return run_bounded(args)
    memory = "16G"
    command = ["systemd-run", "--user", "--scope", "--quiet", "-p", f"MemoryMax={memory}",
               "-p", "MemorySwapMax=0", "-p", f"CPUQuota={args.threads * 100}%", sys.executable,
               str(Path(__file__).resolve()), *sys.argv[1:], "--in-scope"]
    return subprocess.call(command)


if __name__ == "__main__":
    raise SystemExit(main())
