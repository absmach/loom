#!/usr/bin/env python3
"""Run the toy OpenCode/Phi-4 Mini workflow under Linux memory and CPU limits.

Uses only installed Phi-4 Mini weights; never downloads a model or changes global
configuration. Claude still supplies planning/review. All evidence stays in /tmp.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[3]
MODEL = "phi4-mini-loom"
PARAMETERS = {"num_ctx": 2048, "num_batch": 64, "num_thread": 2,
              "num_predict": 128, "temperature": 0, "stop": ["<|end|>", "<|user|>", "<|system|>"]}


def prepare_model_store(source, destination):
    relative = Path("manifests/registry.ollama.ai/library/phi4-mini/latest")
    manifest = json.loads((source / relative).read_text())
    blobs = [manifest["config"], *manifest["layers"]]
    for blob in blobs:
        name = blob["digest"].replace(":", "-")
        if not (source / "blobs" / name).is_file():
            raise RuntimeError(f"Installed Phi-4 Mini blob is missing: {name}")
    (destination / relative).parent.mkdir(parents=True)
    shutil.copyfile(source / relative, destination / relative)
    (destination / "blobs").mkdir()
    for blob in blobs:
        name = blob["digest"].replace(":", "-")
        (destination / "blobs" / name).symlink_to((source / "blobs" / name).resolve())
    return manifest


def select_cpus():
    selected, seen = [], set()
    for cpu in sorted(os.sched_getaffinity(0)):
        topology = Path(f"/sys/devices/system/cpu/cpu{cpu}/topology")
        core = ((topology / "physical_package_id").read_text(),
                (topology / "core_id").read_text())
        if core not in seen:
            seen.add(core)
            selected.append(cpu)
        if len(selected) == 2:
            break
    os.sched_setaffinity(0, selected)
    return selected


def opencode_config(base_url):
    model = f"ollama/{MODEL}"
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
            "npm": "@ai-sdk/openai-compatible", "name": "Private Phi-4 Mini Q4_K_M",
            "options": {"baseURL": base_url + "/v1"},
            # OpenCode otherwise omits the agent's temperature=0. Ollama's
            # OpenAI endpoint defaults an omitted temperature to 1, overriding
            # the model profile's deterministic setting.
            "models": {MODEL: {"name": "Phi-4 Mini (two threads)",
                               "temperature": True,
                               "limit": {"context": 2048, "output": 128}}},
        }},
    }


def run_bounded(args):
    started = time.monotonic()
    workspace = Path(tempfile.mkdtemp(prefix="loom-phi4-", dir="/tmp"))
    print(f"Phi-4 profile and evidence: {workspace}", flush=True)
    manifest = prepare_model_store(args.models_dir, workspace / "models")
    cpus = select_cpus()
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    base_url = f"http://127.0.0.1:{port}"
    (workspace / "opencode.json").write_text(json.dumps(opencode_config(base_url), indent=2))
    metadata = {"model": MODEL, "source_manifest": manifest, "parameters": PARAMETERS,
                "template": (ROOT / "packages/loom_code/scripts/phi4_tools.gotmpl").read_text(),
                "cpus": cpus, "memory_max_bytes": 4 * 1024**3, "timeout_seconds": args.timeout}
    (workspace / "profile.json").write_text(json.dumps(metadata, indent=2))
    env = os.environ.copy()
    env.update({
        "OLLAMA_HOST": f"127.0.0.1:{port}", "OLLAMA_MODELS": str(workspace / "models"),
        "OLLAMA_KEEP_ALIVE": "60s", "OLLAMA_MAX_LOADED_MODELS": "1",
        "OLLAMA_MAX_QUEUE": "1", "OLLAMA_NUM_PARALLEL": "1", "OLLAMA_NO_CLOUD": "1",
        "OLLAMA_NOPRUNE": "1", "OLLAMA_FLASH_ATTENTION": "1", "OLLAMA_KV_CACHE_TYPE": "q8_0",
        "OPENCODE_CONFIG": str(workspace / "opencode.json"),
        "XDG_CONFIG_HOME": str(workspace / "xdg-config"),
        "OPENCODE_DISABLE_DEFAULT_PLUGINS": "true",
    })
    with (workspace / "ollama.log").open("w") as log:
        server = subprocess.Popen(["ollama", "serve"], env=env, stdout=log,
                                  stderr=subprocess.STDOUT, start_new_session=True)
        try:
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
            request = urllib.request.Request(base_url + "/api/create", data=json.dumps({
                "model": MODEL, "from": "phi4-mini", "parameters": PARAMETERS, "stream": False,
                "template": (ROOT / "packages/loom_code/scripts/phi4_tools.gotmpl").read_text(),
            }).encode(), headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(request, timeout=30) as response:
                if json.load(response).get("status") != "success":
                    raise RuntimeError("Creating private Phi-4 profile failed")
            command = [sys.executable, str(ROOT / "packages/loom_code/scripts/run_live_acceptance.py"),
                       "--worker", "opencode", "--model", f"ollama/{MODEL}",
                       "--timeout", str(args.timeout)]
            if args.approve_fixture:
                command.append("--approve-fixture")
            result = subprocess.run(command, env=env, timeout=args.timeout + 30)
            metadata["exit_code"] = result.returncode
            return result.returncode
        finally:
            try:
                os.killpg(server.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                server.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(server.pid, signal.SIGKILL)
                server.wait()
            for line in Path("/proc/self/cgroup").read_text().splitlines():
                if line.startswith("0::"):
                    cgroup = Path("/sys/fs/cgroup") / line[3:].lstrip("/")
                    peak = cgroup / "memory.peak"
                    if peak.exists():
                        metadata["memory_peak_bytes"] = int(peak.read_text())
                    events = cgroup / "memory.events"
                    if events.exists():
                        metadata["memory_events"] = {
                            key: int(value) for key, value in
                            (event.split() for event in events.read_text().splitlines())}
            metadata["elapsed_seconds"] = round(time.monotonic() - started, 2)
            (workspace / "profile.json").write_text(json.dumps(metadata, indent=2))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--timeout", type=int, default=180)
    parser.add_argument("--approve-fixture", action="store_true")
    parser.add_argument("--models-dir", type=Path, default=Path(
        os.environ.get("OLLAMA_MODELS", str(Path.home() / ".ollama/models"))))
    parser.add_argument("--in-scope", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if not 1 <= args.timeout <= 600:
        parser.error("timeout must be between 1 and 600 seconds")
    if sys.platform != "linux":
        parser.error("this resource-limited runner requires Linux and a systemd user session")
    for command in ("systemd-run", "ollama", "opencode"):
        if not shutil.which(command):
            parser.error(f"Missing command: {command}")
    args.models_dir = args.models_dir.resolve()
    if args.in_scope:
        return run_bounded(args)
    command = ["systemd-run", "--user", "--scope", "--quiet",
               "-p", "MemoryMax=4G", "-p", "MemorySwapMax=0", "-p", "CPUQuota=200%",
               sys.executable, str(Path(__file__).resolve()), *sys.argv[1:], "--in-scope"]
    return subprocess.call(command)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (Exception, KeyboardInterrupt) as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        raise SystemExit(1)
