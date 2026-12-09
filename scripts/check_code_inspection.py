#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Qualify real coding and non-coding evidence through one dashboard contract.

Owns a temporary Mix consumer, Git repository and explicit ETS or SQL instances. No live models,
existing preview database, remote repository or branch publication is involved.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import shutil
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts-dir", type=Path,
                        help="New directory to retain fixture patches, checksum manifests and activity HTML")
    parser.add_argument('--postgres', action='store_true')
    args = parser.parse_args()
    if args.postgres:
        assert os.environ.get('LOOM_PG_CODE_TEST') == '1', 'Use check_postgres_code.py'
    if args.artifacts_dir:
        args.artifacts_dir.mkdir(parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="loom-code-inspection-") as directory:
        scratch = Path(directory)
        dashboard = json.dumps(str(ROOT / "packages/loom_dashboard"))
        code = json.dumps(str(ROOT / "packages/loom_code"))
        (scratch / "mix.exs").write_text(f"""defmodule InspectionConsumer.MixProject do
  use Mix.Project
  def project, do: [app: :inspection_consumer, version: "0.1.0", elixir: "~> 1.17", deps: [
    {{:loom_dashboard, path: {dashboard}}}, {{:loom_code, path: {code}}}]]
  def application, do: [extra_applications: [:logger]]
end
""")
        env = {k: v for k, v in os.environ.items() if not k.startswith(("LOOM_", "RELEASE_")) and k not in {
            "MIX_ENV", "MIX_BUILD_PATH", "MIX_DEPS_PATH", "MIX_EXS", "ERL_LIBS", "ERL_FLAGS", "ELIXIR_ERL_OPTIONS", "PHX_SERVER", "PORT"}}
        env["MIX_ENV"] = "dev"
        if args.postgres:
            for key in ('LOOM_PG_CODE_TEST', 'LOOM_PG_TEST_PORT', 'LOOM_PG_TEST_RUNTIME_PASSWORD'):
                env[key] = os.environ[key]
        subprocess.run(["mix", "deps.get"], cwd=scratch, env=env, check=True, timeout=120)
        subprocess.run(["mix", "run", str(ROOT / "packages/loom_code/scripts/qualify_inspection.exs"), str(scratch)],
                       cwd=scratch, env=env, check=True, timeout=120)
        if args.artifacts_dir:
            shutil.copy2(ROOT / "packages/loom_dashboard/priv/static/v1/dashboard.css",
                         args.artifacts_dir / "dashboard.css")
            for provider in ("codex", "claude", "opencode"):
                destination = args.artifacts_dir / provider
                destination.mkdir()
                for filename in ("candidate.patch", "candidate-patch.json", "model-activity.html"):
                    shutil.copy2(scratch / provider / filename, destination / filename)
                page = destination / "model-activity.html"
                fragment = page.read_text()
                page.write_text(
                    '<!doctype html><html lang="en"><meta charset="utf-8">'
                    '<meta name="viewport" content="width=device-width, initial-scale=1">'
                    f'<title>{provider} fixture activity</title>'
                    '<link rel="stylesheet" href="../dashboard.css">'
                    '<body style="margin:0"><main class="loom-dashboard">'
                    '<div class="loom-content" style="width:100%;min-width:0">'
                    + fragment + '</div></main></body></html>')
    print(json.dumps({"result": "passed", "checks": [
        "real coding and non-coding workflows share the bounded dashboard contract",
        "recorded candidate, validation and immutable Git diff render escaped",
        "worktree changes do not retarget evidence; Git diff helpers are disabled",
        "current native and product permissions gate every report",
        "coding candidate navigation and explicit rejection history use the shared approval renderer",
        "local CLI token reports pass through native activity, redaction and the shared model activity panel",
        "Claude reported invocation model identities stay separate from configured aliases; Codex attribution stays unknown",
        "retained absolute CLI reports and workflow sums keep missing custom-agent usage unknown",
        "Codex and Claude CLI fixtures share native measurements; Claude includes per-model cache writes and ignores main-loop-only usage",
        "OpenCode step input includes cache reads/writes; individual step reports render without claiming whole-attempt totals or model attribution",
        "recorded validation provenance keeps its original attempt and Git tree through candidate inspection; legacy evaluator identity stays unknown",
        "recorded failed-to-passed repair evaluations compare through the shared renderer for all three CLI fixtures, distinguishing carried evidence",
        "execution-time runtime, Git and package versions survive candidate handoff and render through the shared environment inventory",
        "candidate lockfile blob identity and declared image digest use the shared environment inventory without reading dependency contents",
        "complete candidate patch reproduces the recorded tree and shares the generic artifact catalog, size and checksum renderer",
        "saved patch requests and metadata fail closed after native or product access revocation",
        "inspection does not approve, publish or start another attempt"]}))


if __name__ == "__main__":
    main()
