#!/usr/bin/env python3
"""One-candidate D3 qualification. Disposable data, no providers or repo commits.

Requires the normal local Erlang/Elixir, C, Python, Node and Playwright toolchain.
Dashboard packaging uses Hex cache/network. Logs, screenshots and a JSON report
are retained in a fresh output directory. Preview servers are never contacted.
"""
import argparse
import hashlib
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
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / "examples/dashboard_host"


def source_digest():
    paths = subprocess.check_output(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--",
         "apps", "packages", "examples", "scripts", "tools/legacy_mnesia_export", "tools/postgres_import", "rebar.config", "rebar.lock"], cwd=ROOT
    ).split(b"\0")
    digest = hashlib.sha256()
    for raw in sorted(set(paths)):
        if not raw or raw.endswith(b".md"):
            continue
        path = ROOT / os.fsdecode(raw)
        if path.is_file():
            data = path.read_bytes()
            digest.update(raw + b"\0" + str(len(data)).encode() + b"\0" + data)
    return digest.hexdigest()


def stop(process):
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGTERM)
        try:
            process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait(timeout=10)


class Qualification:
    def __init__(self, output):
        self.output = output
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith(("LOOM_", "RELEASE_")) and k not in {
                        "MIX_ENV", "MIX_BUILD_PATH", "MIX_DEPS_PATH", "MIX_EXS", "ERL_LIBS",
                        "ERL_FLAGS", "ELIXIR_ERL_OPTIONS", "PHX_SERVER", "PORT", "DEBUG"}}
        self.env.update(LOOM_STORAGE="mnesia")
        self.report = {"result": "running", "base_revision": subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip(),
            "source_sha256": source_digest(), "steps": []}
        self.write()

    def write(self):
        (self.output / "report.json").write_text(json.dumps(self.report, indent=2) + "\n")

    def run(self, name, args, cwd=ROOT, env=None, timeout=300, xref=False):
        print(f"START {name}", flush=True)
        start = time.monotonic()
        log = self.output / f"{name}.log"
        step = {"name": name, "command": list(map(str, args)), "log": log.name, "result": "running"}
        self.report["steps"].append(step)
        self.write()
        with log.open("w") as stream:
            process = subprocess.Popen(args, cwd=cwd, env=self.env | (env or {}),
                                       stdout=stream, stderr=subprocess.STDOUT, start_new_session=True)
            try:
                status = process.wait(timeout=timeout)
            finally:
                stop(process)
        text = re.sub(r"\x1b\[[0-9;]*m", "", log.read_text(errors="replace"))
        allowed_warnings = False
        if xref:
            warnings = [line for line in text.splitlines() if "Warning:" in line]
            allowed_warnings = bool(warnings) and all("is unused export (Xref)" in line for line in warnings)
            step["unused_exports"] = len(warnings) if allowed_warnings else 0
            allowed_warnings = allowed_warnings and "undefined" not in text.lower() and status in (0, 1)
        passed = (status == 0 and not warnings) or allowed_warnings if xref else status == 0
        step.update(exit_code=status, seconds=round(time.monotonic() - start, 2),
                    result="passed" if passed else "failed")
        matches = re.findall(r"(\d+ tests, \d+ failures|Result: [^\n]+)", text)
        if matches:
            step["test_summary"] = matches
        self.write()
        if step["result"] != "passed":
            raise RuntimeError(f"{name} failed; see {log}\n{text[-4000:]}")
        print(f"PASS  {name} ({step['seconds']}s)", flush=True)

    def fresh_xref(self):
        with tempfile.TemporaryDirectory(prefix="loom-d3-xref-") as directory:
            scratch = Path(directory)
            shutil.copy2(ROOT / "rebar.config", scratch / "rebar.config")
            shutil.copy2(ROOT / "rebar.lock", scratch / "rebar.lock")
            for app in ("loom_core", "loom_store"):
                for folder in ("src", "include", "priv"):
                    source = ROOT / "apps" / app / folder
                    if source.exists():
                        shutil.copytree(source, scratch / "apps" / app / folder)
            # Keep dependency compilation diagnostics separate from Xref's
            # undefined-call/unused-export gate (OTP 29 warns on epgsql's catch).
            self.run("native-build", ["rebar3", "compile"], cwd=scratch)
            self.run("native-xref", ["rebar3", "xref"], cwd=scratch, xref=True)

    def browser(self):
        with tempfile.TemporaryDirectory(prefix="loom-d3-browser-") as directory:
            with socket.socket() as listener:
                listener.bind(("127.0.0.1", 0))
                port = listener.getsockname()[1]
            env = self.env | {"PHX_SERVER": "true", "PORT": str(port), "MIX_ENV": "dev",
                              "LOOM_DEMO_SEED": "true",
                              "LOOM_MNESIA_DIR": str(Path(directory) / "mnesia"),
                              "LOOM_BUDGET_MICROUNITS": "1000000"}
            with (self.output / "browser-host.log").open("w") as log:
                host = subprocess.Popen(["mix", "run", "--no-halt"], cwd=HOST, env=env,
                                        stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
                try:
                    base = f"http://127.0.0.1:{port}"
                    deadline = time.monotonic() + 60
                    while True:
                        try:
                            with urllib.request.urlopen(base + "/loom", timeout=2) as response:
                                if "Product brief" in response.read().decode():
                                    break
                        except (OSError, urllib.error.URLError):
                            pass
                        if host.poll() is not None or time.monotonic() > deadline:
                            raise RuntimeError("Browser host startup failed; see browser-host.log")
                        time.sleep(0.1)
                    self.run("browser", ["node", "scripts/check_dashboard_browser.cjs"], timeout=300,
                             env={"LOOM_DASHBOARD_URL": base, "LOOM_CHECK_BUDGET": "1",
                                  "LOOM_SCREENSHOTS": str(self.output / "dashboard")})
                finally:
                    stop(host)

    def check(self):
        self.run("toolchain", ["elixir", "--version"])
        self.run("architecture", ["python3", "scripts/check_architecture.py"])
        self.run("diff", ["git", "diff", "--check"])
        self.run("native", ["rebar3", "eunit"])
        self.fresh_xref()
        for name, path in [("sdk", "packages/loom_elixir"), ("code", "packages/loom_code"),
                           ("dashboard", "packages/loom_dashboard"), ("remote", "examples/remote_host"),
                           ("host", "examples/dashboard_host")]:
            if name == "remote":
                # The example now requires PostgreSQL; this gate includes its
                # integration tests and seven-VM recovery on isolated databases.
                self.run(name, ["python3", "scripts/check_remote_host.py", "--output",
                               str(self.output / "remote-postgres")], timeout=900)
            else:
                self.run(name, ["mix", "test"], cwd=ROOT / path,
                         env={"LOOM_BUDGET_MICROUNITS": "1000000"} if name == "host" else {})
            files = ["mix.exs"] + sorted(str(p.relative_to(ROOT / path))
                for folder in ("lib", "test", "config") for p in (ROOT / path / folder).rglob("*")
                if p.suffix in (".ex", ".exs", ".heex"))
            self.run(name + "-format", ["mix", "format", "--check-formatted", *files], cwd=ROOT / path)
        self.run("host-retention", ["mix", "test", "--only", "retention"], cwd=HOST,
                 env={"LOOM_EVENT_HISTORY_LIMIT": "2"})
        self.run("host-postgres", ["python3", "scripts/check_postgres_dashboard.py", "--output",
                                  str(self.output / "dashboard-postgres")], timeout=2400)
        self.run("embedded-postgres", ["python3", "scripts/check_postgres_embedded.py", "--output",
                                      str(self.output / "embedded-postgres")], timeout=1200)
        for check in ("host_effect_recovery", "host_restore", "host_retry", "host_scheduled_retry",
                      "host_repair", "host_recurring_schedule", "code_inspection", "embedded_package", "dashboard_package"):
            args = ["python3", f"scripts/check_{check}.py"]
            if check == "code_inspection":
                args += ["--artifacts-dir", str(self.output / "code-inspection-artifacts")]
            self.run(check, args, timeout=900)
        self.run("postgres-staging", ["python3", "scripts/check_postgres_staging.py", "--output",
                                     str(self.output / "postgres-staging")], timeout=600)
        self.run("postgres-projection", ["python3", "scripts/check_postgres_projection.py", "--output",
                                        str(self.output / "postgres-projection")], timeout=600)
        self.run("postgres-semantics", ["python3", "scripts/check_postgres_semantics.py", "--output",
                                       str(self.output / "postgres-semantics")], timeout=1200)
        self.run("legacy-export", ["python3", "scripts/check_legacy_export.py", "--output",
                                  str(self.output / "legacy-export")], timeout=300)
        self.run("postgres-migration", ["python3", "scripts/check_postgres_migration.py", "--output",
                                       str(self.output / "postgres-migration")], timeout=1200)
        self.run("code-release", ["mix", "release", "--overwrite"], cwd=ROOT / "packages/loom_code",
                 env={"MIX_ENV": "prod"}, timeout=300)
        self.browser()
        if source_digest() != self.report["source_sha256"]:
            raise RuntimeError("Candidate source changed during qualification; rerun on stable sources")
        self.report["result"] = "passed"
        self.write()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, help="New directory for logs and report (default: /tmp/loom-d3-release-*)")
    args = parser.parse_args()
    if args.output:
        args.output.mkdir(parents=True, exist_ok=False)
        output = args.output.resolve()
    else:
        output = Path(tempfile.mkdtemp(prefix="loom-d3-release-"))
    run = Qualification(output)
    print(f"Evidence: {output}", flush=True)
    try:
        run.check()
    except BaseException as error:
        run.report.update(result="failed", error=str(error))
        run.write()
        raise
    print(f"D3 supported-profile qualification passed: {output / 'report.json'}", flush=True)


if __name__ == "__main__":
    main()
