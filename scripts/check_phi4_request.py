#!/usr/bin/env python3
"""Check the real OpenCode Phi-4 request without loading or calling any model.

An isolated OpenCode process sends its first request to a local capture server,
which deliberately returns HTTP 400. Success means the captured request has the
configured deterministic sampling, token limit, and Bash tool. Evidence stays in
a private /tmp directory; no Ollama process or cloud generation is used.
"""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True
from run_phi4_acceptance import MODEL, opencode_config


def verify_request(request, config):
    """Check the HTTP payload, not merely OpenCode's input configuration."""
    checks = {
        "phi4_model": request.get("model") == MODEL,
        "temperature_zero": type(request.get("temperature")) in (int, float)
                            and request["temperature"] == 0,
        "max_tokens_128": type(request.get("max_tokens")) is int
                          and request["max_tokens"] == 128,
        # Context size is client configuration, not an OpenAI chat body field.
        "context_config_2048": config["provider"]["ollama"]["models"][MODEL]
                              ["limit"]["context"] == 2048,
        "only_bash_tool": [tool.get("function", {}).get("name")
                           for tool in request.get("tools", [])] == ["bash"],
    }
    return checks


def isolated_env(workspace, config_path):
    # Retain basic process settings, without cloud credentials or agent overrides.
    env = {key: os.environ[key] for key in ("PATH", "HOME", "SHELL", "LANG", "LC_ALL", "TZ")
           if key in os.environ}
    for name in ("CONFIG", "DATA", "STATE", "CACHE"):
        directory = workspace / f"xdg-{name.lower()}"
        directory.mkdir()
        env[f"XDG_{name}_HOME"] = str(directory)
    test_home = workspace / "opencode-home"
    test_home.mkdir()
    env.update({
        "OPENCODE_TEST_HOME": str(test_home),
        "OPENCODE_TEST_MANAGED_CONFIG_DIR": str(workspace / "managed-config"),
        "OPENCODE_CONFIG": str(config_path),
        "OPENCODE_DISABLE_DEFAULT_PLUGINS": "true",
        "OPENCODE_DISABLE_MODELS_FETCH": "true",
        "OPENCODE_DISABLE_AUTOUPDATE": "true",
        "OPENCODE_DISABLE_PROJECT_CONFIG": "true",
        "OPENCODE_DISABLE_EXTERNAL_SKILLS": "true",
        "OPENCODE_DISABLE_CLAUDE_CODE": "true",
        "OPENCODE_DISABLE_LSP_DOWNLOAD": "true",
        "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_SYSTEM": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
    })
    return env


def stop_process(process):
    # The CLI owns a fresh process group, so cleanup cannot target other agents.
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(process.pid, sig)
        except ProcessLookupError:
            break
        try:
            process.wait(timeout=2)
        except subprocess.TimeoutExpired:
            continue
        # Remove remaining children even if their parent already exited.
        if sig == signal.SIGTERM:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        break
    process.wait(timeout=2)


def run_probe(opencode, timeout):
    workspace = Path(tempfile.mkdtemp(prefix="loom-phi4-request-", dir="/tmp"))
    print(f"Phi-4 request evidence: {workspace}", flush=True)
    started = time.monotonic()
    report = {"status": "failed", "mode": "request-capture-no-inference",
              "evidence_directory": str(workspace), "expected_stub_status": 400}
    requests = []

    class Capture(BaseHTTPRequestHandler):
        def setup(self):
            super().setup()
            self.connection.settimeout(2)

        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= 1024 * 1024:
                self.send_error(413)
                return
            request = json.loads(self.rfile.read(length))
            requests.append({"path": self.path, "body": request})
            (workspace / "requests.json").write_text(json.dumps(requests, indent=2))
            body = json.dumps({"error": {"message": "Intentional Phi-4 request capture; no inference.",
                                        "type": "invalid_request_error", "code": "capture_only"}}).encode()
            self.send_response(400)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_args):
            pass

    process = None
    server = None
    thread = None
    try:
        server = ThreadingHTTPServer(("127.0.0.1", 0), Capture)
        server.daemon_threads = True
        config = opencode_config(f"http://127.0.0.1:{server.server_port}")
        config_path = workspace / "opencode.json"
        config_path.write_text(json.dumps(config, indent=2))
        env = isolated_env(workspace, config_path)
        repo = workspace / "repo"
        repo.mkdir()
        subprocess.run(["git", "init", "--quiet", "-b", "main", str(repo)],
                       env=env, check=True, timeout=3)
        (repo / "README.md").write_text("Disposable Phi-4 request capture fixture.\n")
        report["opencode_version"] = subprocess.check_output(
            [opencode, "--version"], env=env, text=True, timeout=3).strip()
        thread = threading.Thread(target=server.serve_forever,
                                  kwargs={"poll_interval": 0.05}, daemon=True)
        thread.start()
        with (workspace / "opencode.log").open("w") as log:
            process = subprocess.Popen(
                [opencode, "run", "--format", "json", "--model", f"ollama/{MODEL}",
                 "--agent", "loom-fixture", "Read README.md using bash and report what it says."],
                cwd=repo, env=env, stdin=subprocess.DEVNULL,
                stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
            report["opencode_exit_code"] = process.wait(timeout=timeout)
        captured = [r["body"] for r in requests if r["path"] == "/v1/chat/completions"]
        if len(captured) != 1 or len(requests) != 1:
            raise RuntimeError(f"Expected one chat request; captured {len(captured)} chat / {len(requests)} total")
        request = captured[0]
        report["checks"] = verify_request(request, config)
        report["request"] = {key: request.get(key) for key in ("model", "temperature", "max_tokens")}
        report["request"]["tools"] = [t.get("function", {}).get("name") for t in request.get("tools", [])]
        if not all(report["checks"].values()):
            failed = [name for name, passed in report["checks"].items() if not passed]
            raise RuntimeError("Request checks failed: " + ", ".join(failed))
        report["status"] = "passed"
    except (Exception, KeyboardInterrupt) as exc:
        report["error"] = str(exc) or type(exc).__name__
    finally:
        if process is not None:
            stop_process(process)
        if server is not None:
            if thread is not None:
                server.shutdown()
                thread.join(timeout=2)
            server.server_close()
        report["elapsed_seconds"] = round(time.monotonic() - started, 2)
        (workspace / "result.json").write_text(json.dumps(report, indent=2))
        print(json.dumps(report, indent=2), flush=True)
    return 0 if report["status"] == "passed" else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--timeout", type=int, default=20,
                        help="OpenCode deadline in seconds (1–25; default: 20)")
    args = parser.parse_args()
    if not 1 <= args.timeout <= 25:
        parser.error("timeout must be between 1 and 25 seconds")
    opencode = shutil.which("opencode")
    if not opencode or not shutil.which("git"):
        parser.error("installed opencode and git commands are required")
    return run_probe(opencode, args.timeout)


if __name__ == "__main__":
    raise SystemExit(main())
