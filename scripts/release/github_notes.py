#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""github_notes.py TAG: the tag's release notes as GitHub's release text.

Reads docs/releases/TAG.md at the tag, drops the title, makes relative links absolute at
the tag and joins hard-wrapped lines (GitHub keeps every line break of a release text).
"""
import re
import subprocess
import sys

REPOSITORY = "https://github.com/absmach/loom"


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    tag = sys.argv[1]
    text = subprocess.check_output(["git", "show", f"{tag}:docs/releases/{tag}.md"], text=True)
    text = re.sub(r"\]\(\.\./([^)]+)\)", rf"]({REPOSITORY}/blob/{tag}/docs/\1)", text)
    out, code = [], False
    for line in text.split("\n")[1:]:
        if line.lstrip().startswith("```"):
            code = not code
            out.append(line)
            continue
        starts = re.match(r"\s*([-*|#>]|\d+\.)\s?", line) and not line.startswith("**")
        if (code or not line.strip() or starts or not out or not out[-1].strip() or out[-1].startswith("#")
                or out[-1].lstrip().startswith(("```", "|"))):
            out.append(line)
        else:
            out[-1] += " " + line.strip()
    print("\n".join(out).strip())


if __name__ == "__main__":
    main()
