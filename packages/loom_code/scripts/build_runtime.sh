#!/bin/sh
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

set -eu
package_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
source_file="$package_dir/c_src/loom_process_guard.c"
binary_file="$package_dir/priv/loom_process_guard"
if [ ! -x "$binary_file" ] || [ "$source_file" -nt "$binary_file" ] || [ "$0" -nt "$binary_file" ]; then
    mkdir -p "$package_dir/priv"
    "${CC:-cc}" -std=c11 -O2 -Wall -Wextra -Werror "$source_file" -o "$binary_file.tmp"
    mv "$binary_file.tmp" "$binary_file"
fi
