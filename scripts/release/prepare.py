#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Get a machine ready for Loom's release checks.

Fetches every Elixir example's and package's locked dependencies, and installs the AI
libraries the SDK adapter tests use, which are no dependency of the SDKs:
``ai`` 7 and ``@ai-sdk/mcp`` (npm) and ``openai-agents`` and ``cryptography`` (pip). They go to
``$LOOM_RELEASE_CACHE`` (default ``~/.cache/loom-release``), kept between releases;
--refresh installs them again. Prints the environment the checks need.
"""
import argparse
import os
import pathlib
import shutil
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]


def run(command, cwd=ROOT):
    print("+", " ".join(map(str, command)), f"(in {cwd.relative_to(ROOT) if cwd.is_relative_to(ROOT) else cwd})",
          flush=True)
    subprocess.run(command, cwd=cwd, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--refresh", action="store_true", help="install the AI libraries again")
    parser.add_argument("--no-deps", action="store_true", help="skip fetching Mix dependencies")
    args = parser.parse_args()
    cache = pathlib.Path(os.environ.get("LOOM_RELEASE_CACHE") or pathlib.Path.home() / ".cache" / "loom-release")
    ai, agents = cache / "ai-sdk", cache / "agents-sdk"

    if not args.no_deps:
        projects = sorted(p.parent for folder in ("packages", "examples") for p in (ROOT / folder).glob("*/mix.exs"))
        for project in projects:
            run(["mix", "deps.get"], cwd=project)

    for tool in ("npm", "node", "go"):
        if not shutil.which(tool):
            sys.exit(f"{tool} is not installed: the SDK harness needs it")
    if args.refresh or not (ai / "node_modules" / "@ai-sdk" / "mcp" / "package.json").is_file():
        shutil.rmtree(ai, ignore_errors=True)
        run(["npm", "install", "--prefix", ai, "--ignore-scripts", "--no-audit", "--no-fund", "ai@7", "@ai-sdk/mcp"])
    if args.refresh or not (agents / "agents" / "__init__.py").is_file():
        shutil.rmtree(agents, ignore_errors=True)
        run([sys.executable, "-m", "pip", "install", "--quiet", "--target", agents, "openai-agents", "cryptography"])

    print("\nReady. Export these before the release checks:")
    print(f"export LOOM_AI_SDK_DIR={ai}")
    print(f"export LOOM_OPENAI_AGENTS_DIR={agents}")


if __name__ == "__main__":
    main()
