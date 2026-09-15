#!/bin/sh
set -eu

VALUE="$(tr -d '\n' < retry_limit.txt)"
case "$VALUE" in
    3|5) ;;
    *) echo "retry_limit.txt must contain exactly 3 or 5, got: $VALUE" >&2; exit 1 ;;
esac
grep -Fq "$VALUE" CHANGELOG.md
