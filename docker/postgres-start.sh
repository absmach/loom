#!/bin/sh
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

set -eu
# Only database startup sees administrative credentials. They never enter the
# Loom runtime container. Copy TLS files for PostgreSQL's ownership requirements.
export POSTGRES_PASSWORD="$(cat /run/secrets/admin.password)"
export LOOM_PG_RUNTIME_PASSWORD="$(cat /run/secrets/runtime.password)"
mkdir -p /tmp/loom-tls
cp /run/secrets/postgres.crt /tmp/loom-tls/server.crt
cp /run/secrets/postgres.key /tmp/loom-tls/server.key
chown -R postgres:postgres /tmp/loom-tls
chmod 700 /tmp/loom-tls
chmod 600 /tmp/loom-tls/server.key
exec /usr/local/bin/docker-entrypoint.sh "$@"
