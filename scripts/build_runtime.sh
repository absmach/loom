#!/bin/sh
set -eu
# The binary is included in the runtime application's priv directory by relx.
source_file=apps/loom_runtime/c_src/loom_process_guard.c
binary_file=apps/loom_runtime/priv/loom_process_guard
if [ ! -x "$binary_file" ] || [ "$source_file" -nt "$binary_file" ] || [ "$0" -nt "$binary_file" ]; then
    mkdir -p apps/loom_runtime/priv
    "${CC:-cc}" -std=c11 -O2 -Wall -Wextra -Werror "$source_file" -o "$binary_file.tmp"
    mv "$binary_file.tmp" "$binary_file"
fi
