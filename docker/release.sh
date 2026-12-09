#!/bin/sh
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

set -eu
# Keep release RPC credentials out of image layers and support the host UID.
export RELEASE_COOKIE="$(cat "$LOOM_RELEASE_COOKIE_FILE")"
exec "$@"
