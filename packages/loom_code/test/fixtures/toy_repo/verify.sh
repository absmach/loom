#!/bin/sh
set -eu

[ "$(tr -d '\n' < counter.txt)" = "1" ]
grep -Fq "Counter initialized to 1." CHANGELOG.md
