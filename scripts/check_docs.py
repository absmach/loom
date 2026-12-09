#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Check repository Markdown links and heading anchors without network access."""
from __future__ import annotations

import html
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parent.parent
# This supplied brief is an unmodified upstream document. Its relative links
# belong to Synth, as explained in the adjacent integration-briefs README.
UPSTREAM_BRIEF = ROOT / "docs/archive/design/integration-briefs/synth.md"


def prose(text: str) -> str:
    """Drop fenced code while preserving line numbers for diagnostics."""
    result = []
    fence = None
    for line in text.splitlines():
        match = re.match(r"^\s{0,3}(`{3,}|~{3,})", line)
        if fence:
            if match and match[1][0] == fence[0] and len(match[1]) >= len(fence):
                fence = None
            result.append("")
        elif match:
            fence = match[1]
            result.append("")
        else:
            result.append(line)
    return "\n".join(result)


def anchors(text: str) -> set[str]:
    text = prose(text)
    found = set(re.findall(r'<(?:a|h[1-6])\b[^>]*\bid=["\']([^"\']+)', text))
    counts: dict[str, int] = {}
    for title in re.findall(r"^ {0,3}#{1,6}\s+(.+?)\s*#*\s*$", text, re.MULTILINE):
        title = re.sub(r"!?\[([^\]]+)\]\([^)]*\)", r"\1", title)
        title = re.sub(r"<[^>]+>", "", title)
        slug = html.unescape(title).lower()
        slug = "".join(c for c in slug if c.isalnum() or c in " _-").replace(" ", "-")
        count = counts.get(slug, 0)
        counts[slug] = count + 1
        found.add(f"{slug}-{count}" if count else slug)
    return found


def destinations(text: str):
    text = prose(text)
    patterns = [
        r'!?\[[^\]\n]*\]\(\s*(<[^>]+>|[^\s)]+)(?:\s+["\'][^\n]*?["\'])?\s*\)',
        r'^\s{0,3}\[[^\]\n]+\]:\s*(<[^>]+>|\S+)',
        r'<[^>]+\b(?:href|src)=["\']([^"\']+)["\']',
    ]
    for pattern in patterns:
        for match in re.finditer(pattern, text, re.MULTILINE):
            yield text.count("\n", 0, match.start()) + 1, html.unescape(match[1].strip("<>"))


def main() -> int:
    tracked = subprocess.check_output(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=ROOT
    ).decode().split("\0")
    docs = sorted({ROOT / name for name in tracked if name.endswith(".md") and (ROOT / name).is_file()})
    cache: dict[Path, set[str]] = {}
    errors = []
    checked = 0
    upstream = 0
    for source in docs:
        for line, destination in destinations(source.read_text()):
            parts = urlsplit(destination)
            if parts.scheme or parts.netloc or destination.startswith("/"):
                continue
            if source == UPSTREAM_BRIEF and parts.path.startswith("../../"):
                upstream += 1
                continue
            target = (source.parent / unquote(parts.path)).resolve() if parts.path else source
            checked += 1
            reason = None
            if not target.exists():
                reason = "missing target"
            elif parts.fragment and target.is_file() and target.suffix == ".md":
                if target not in cache:
                    cache[target] = anchors(target.read_text())
                if unquote(parts.fragment) not in cache[target]:
                    reason = "missing heading/anchor"
            if reason:
                errors.append(f"{source.relative_to(ROOT)}:{line}: {reason}: {destination}")
    for error in errors:
        print(error)
    print(f"Checked {len(docs)} Markdown files and {checked} local links: {len(errors)} errors.")
    print(f"Preserved {upstream} upstream-only references in the original Synth brief.")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
