#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Change Loom's version everywhere it is written: bump.py OLD NEW, for example 0.5.0 0.6.0.

Every file below must hold OLD, or nothing is changed. Afterwards the tree is searched
for OLD outside the release history, so a new place that names the version is seen.
"""
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]

FILES = [
    ".github/ISSUE_TEMPLATE/bug_report.yaml",
    "README.md",
    "apps/loom_core/mix.exs",
    "apps/loom_core/src/loom_core.app.src",
    "apps/loom_store/mix.exs",
    "apps/loom_store/src/loom_store.app.src",
    "apps/loom_trace/mix.exs",
    "apps/loom_trace/src/loom_trace.app.src",
    "docs/README.md",
    "docs/durable-server.md",
    "docs/internal/roadmap.md",
    "packages/loom_airlock/mix.exs",
    "packages/loom_authoring/mix.exs",
    "packages/loom_client/mix.exs",
    "packages/loom_code/mix.exs",
    "packages/loom_dashboard/mix.exs",
    "packages/loom_elixir/README.md",
    "packages/loom_elixir/mix.exs",
    "packages/loom_js/package.json",
    "packages/loom_python/pyproject.toml",
    "packages/loom_python/src/loom_worker/__init__.py",
    "packages/loom_server/README.md",
    "packages/loom_server/mix.exs",
    "packages/loom_service/mix.exs",
    "scripts/loom.py",
]

# Places that name earlier versions on purpose.
HISTORY = (":!docs/releases", ":!docs/internal/qualification", ":!docs/archive", ":!*.lock",
           ":!.github/workflows/release.yml", ":!scripts/release/bump.py")


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    old, new = sys.argv[1], sys.argv[2]
    texts = {name: (ROOT / name).read_text() for name in FILES}
    lacking = [name for name, text in texts.items() if old not in text]
    if lacking:
        sys.exit(f"{old} is not in: " + ", ".join(lacking))
    for name, text in texts.items():
        (ROOT / name).write_text(text.replace(old, new))
        print(text.count(old), name)
    left = subprocess.run(["git", "grep", "-n", "-F", old, "--", ".", *HISTORY], cwd=ROOT,
                          capture_output=True, text=True).stdout
    if left:
        print(f"\n{old} is still written here (add the file to FILES if it names the current version):\n{left}")
    if not (ROOT / "docs" / "releases" / f"v{new}.md").is_file():
        print(f"\nWrite docs/releases/v{new}.md: the READMEs now link to it.")


if __name__ == "__main__":
    main()
