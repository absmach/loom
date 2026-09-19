#!/usr/bin/env python3
"""Qualify real dashboard viewers alongside public SDK writes in disposable Mnesia.

No models, preview servers, external receivers, commits or direct store writes.
Requires the existing local toolchain, built assets and Playwright Chromium.
"""
import argparse
import json
import os
from pathlib import Path
import platform
import socket
import subprocess
import tempfile
import time

from check_d3_release import ROOT, HOST, Qualification, source_digest, stop


def wait_file(path, process, timeout):
    deadline = time.monotonic() + timeout
    while not path.exists():
        if process.poll() is not None or time.monotonic() > deadline:
            raise RuntimeError(f"Fixture exited or timed out waiting for {path}; see server.log")
        time.sleep(0.1)
    return json.loads(path.read_text())


def profile(output, env, runs, viewers):
    directory = output / f"runs-{runs}-viewers-{viewers}"
    directory.mkdir()
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    with tempfile.TemporaryDirectory(prefix="loom-d4-load-store-") as store:
        runtime = env | {"MIX_ENV": "dev", "PHX_SERVER": "true", "PORT": str(port),
                         "LOOM_MNESIA_DIR": str(Path(store) / "mnesia"),
                         "LOOM_BUDGET_MICROUNITS": "1000000", "LOOM_LOAD_OUTPUT": str(directory),
                         "LOOM_LOAD_RUNS": str(runs), "LOOM_LOAD_VIEWERS": str(viewers),
                         "LOOM_DASHBOARD_URL": f"http://127.0.0.1:{port}"}
        with (directory / "server.log").open("w") as log:
            server = subprocess.Popen(["mix", "run", "--no-start", "../../scripts/check_dashboard_load.exs"],
                                      cwd=HOST, env=runtime, stdout=log, stderr=subprocess.STDOUT,
                                      start_new_session=True)
            try:
                wait_file(directory / "ready.json", server, 300)
                with (directory / "browser.log").open("w") as browser_log:
                    browser = subprocess.Popen(["node", "scripts/check_dashboard_load.cjs"], cwd=ROOT,
                        env=runtime, stdout=browser_log, stderr=subprocess.STDOUT, start_new_session=True)
                    try:
                        if browser.wait(timeout=180) != 0:
                            raise RuntimeError(f"Browser load failed; see {directory / 'browser.log'}")
                    finally:
                        stop(browser)
                if server.wait(timeout=30) != 0:
                    raise RuntimeError(f"Server load failed; see {directory / 'server.log'}")
            finally:
                stop(server)
    server = json.loads((directory / "server.json").read_text())
    browser = json.loads((directory / "browser.json").read_text())
    memory = server["memory"]["samples"]
    # Qualification gates, fixed before measurement. These are this fixture's
    # envelope, not production SLOs or extrapolated throughput guarantees.
    checks = {
        "all_80_workflows_completed": server["produced"] == 80,
        "list_p95_under_2000ms": server["measurements_ms"]["list"]["p95"] < 2000,
        "history_p95_under_2000ms": server["measurements_ms"]["history"]["p95"] < 2000,
        "completion_p95_under_5000ms": server["producer"]["p95"] < 5000,
        "offered_lag_max_under_2000ms": server["offered_lag"]["max"] < 2000,
        "vm_sampled_peak_under_1GiB": max(s["vm_bytes"] for s in memory) < 1024 ** 3,
        "viewer_sampled_peak_under_32MiB": max(s["largest_viewer_bytes"] for s in memory) < 32 * 1024 ** 2,
        "viewer_mailbox_under_100": max(s["max_viewer_queue"] for s in memory) < 100,
        "all_viewers_closed": server["memory"]["settled"]["live_viewers"] == 0,
        "browser_errors_zero": browser["errors"] == [],
    }
    if viewers:
        checks.update(
            interaction_p95_under_3000ms=browser["interaction_ms"]["p95"] < 3000,
            render_p95_under_500ms=server["measurements_ms"]["render"]["p95"] < 500,
            all_viewers_observed=max(s["live_viewers"] for s in memory) >= viewers,
            patch_gap_max_under_10000ms=all((p["patch_gap_ms"]["max"] or 0) < 10000 for p in browser["pages"]))
    result = {"runs": runs, "viewers": viewers, "checks": checks,
              "result": "passed" if all(checks.values()) else "failed", "server": server, "browser": browser}
    (directory / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="New evidence directory")
    parser.add_argument("--profiles", default="100:1,1000:0,1000:8", help="stored primary runs:browser viewers")
    args = parser.parse_args()
    profiles = [tuple(map(int, item.split(":"))) for item in args.profiles.split(",")]
    if not profiles or any(not (10 <= runs <= 5000 and 0 <= viewers <= 32) for runs, viewers in profiles):
        parser.error("use 10..5000 runs and 0..32 viewers")
    args.output.mkdir(parents=True, exist_ok=False)
    output = args.output.resolve()
    qualification = Qualification(output)
    env = qualification.env
    report = {"result": "running", "base_revision": qualification.report["base_revision"],
              "source_sha256": source_digest(), "machine": {"platform": platform.platform(),
              "logical_cpus": os.cpu_count()}, "profiles": []}
    for command, name in [(["elixir", "--version"], "toolchain.txt"), (["lscpu"], "cpu.txt")]:
        (output / name).write_text(subprocess.check_output(command, cwd=ROOT, env=env, text=True))
    try:
        for runs, viewers in profiles:
            print(f"START {runs} runs / {viewers} browser viewers / 4 SDK readers", flush=True)
            sample = profile(output, env, runs, viewers)
            report["profiles"].append(sample)
            print(f"{sample['result'].upper()} {runs}:{viewers}", flush=True)
        assert report["source_sha256"] == source_digest(), "Source changed during measurement"
        report["result"] = "passed" if all(p["result"] == "passed" for p in report["profiles"]) else "failed"
    except BaseException as error:
        report.update(result="failed", error=str(error))
        raise
    finally:
        (output / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    if report["result"] != "passed":
        raise SystemExit("Qualification gates failed; see report.json")
    print(f"PASS: {output / 'report.json'}", flush=True)


if __name__ == "__main__":
    main()
