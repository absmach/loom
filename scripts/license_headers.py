# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0
"""Check, or with --fix add, the Apache-2.0 header on every tracked source file.

Generated output, data, documentation and SQL migrations are excluded: migrations
are checksummed by the store, so their bytes must never change.
"""

import argparse
import fnmatch
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
MARKER = "Copyright (c) Abstract Machines"
LINES = [MARKER, "SPDX-License-Identifier: Apache-2.0"]

HASH = {".ex", ".exs", ".py", ".sh", ".yml", ".yaml", ".toml"}
ERLANG = {".erl", ".hrl", ".escript"}
SLASH = {".js", ".cjs", ".mjs", ".ts", ".go"}
BLOCK = {".css", ".c"}
NAMES = {"Dockerfile": "#", "rebar.config": "%%"}
SUFFIXES = {".app.src": "%%"}

EXCLUDE = [
    "docs/*",
    "*/priv/guide/*",
    "packages/loom_dashboard/priv/static/v1/dashboard.css",
    "examples/dashboard_host/priv/static/assets/app.js",
]


def style(path):
    name = path.name
    if name in NAMES:
        return NAMES[name]
    for suffix, prefix in SUFFIXES.items():
        if name.endswith(suffix):
            return prefix
    ext = path.suffix
    if ext in HASH:
        return "#"
    if ext in ERLANG:
        return "%%"
    if ext in SLASH:
        return "//"
    if ext in BLOCK:
        return "/*"
    return None


def header(prefix):
    if prefix == "/*":
        return "/*\n" + "".join(f" * {line}\n" for line in LINES) + " */\n"
    return "".join(f"{prefix} {line}\n" for line in LINES)


def files():
    out = subprocess.run(["git", "ls-files", "-z"], cwd=ROOT, check=True,
                         capture_output=True).stdout.decode()
    for rel in filter(None, out.split("\0")):
        if any(fnmatch.fnmatch(rel, pattern) for pattern in EXCLUDE):
            continue
        path = ROOT / rel
        prefix = style(path)
        if prefix and path.is_file():
            yield rel, path, prefix


def add(path, prefix):
    text = path.read_text()
    lines = text.splitlines(keepends=True)
    keep = 0
    # A shebang stays first; an escript's emulator-arguments line must stay second.
    if lines and lines[0].startswith("#!"):
        keep = 1
        if len(lines) > 1 and lines[1].startswith("%%!"):
            keep = 2
    rest = "".join(lines[keep:])
    # The blank line keeps the header out of Go's package comment and EDoc.
    separator = "" if rest.startswith("\n") or not rest else "\n"
    path.write_text("".join(lines[:keep]) + header(prefix) + separator + rest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fix", action="store_true", help="add missing headers")
    args = parser.parse_args()
    missing = []
    for rel, path, prefix in files():
        if MARKER in "".join(path.read_text().splitlines(keepends=True)[:5]):
            continue
        if args.fix:
            add(path, prefix)
        missing.append(rel)
    if missing and not args.fix:
        print("Missing the license header:", *missing, sep="\n  ")
        print("Run: python3 scripts/license_headers.py --fix")
        return 1
    if args.fix:
        print(f"Added the license header to {len(missing)} files.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
