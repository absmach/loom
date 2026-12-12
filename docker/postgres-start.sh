#!/bin/sh
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

set -eu
# Only database startup sees administrative credentials. They never enter the
# Loom runtime container, nor this one's environment: the image and init.sh read
# them from files (POSTGRES_PASSWORD_FILE, LOOM_PG_RUNTIME_PASSWORD_FILE) after
# dropping to the postgres user, and PostgreSQL wants its TLS key owned by itself
# and private. A mounted secret is neither, so copy all of them as root first.
mkdir -p /tmp/loom-tls /tmp/loom-secrets
cp /run/secrets/postgres.crt /tmp/loom-tls/server.crt
cp /run/secrets/postgres.key /tmp/loom-tls/server.key
cp /run/secrets/admin.password /run/secrets/runtime.password /tmp/loom-secrets/
chown -R postgres:postgres /tmp/loom-tls /tmp/loom-secrets
chmod 700 /tmp/loom-tls /tmp/loom-secrets
chmod 600 /tmp/loom-tls/server.key /tmp/loom-secrets/*
export POSTGRES_PASSWORD_FILE=/tmp/loom-secrets/admin.password
export LOOM_PG_RUNTIME_PASSWORD_FILE=/tmp/loom-secrets/runtime.password
exec /usr/local/bin/docker-entrypoint.sh "$@"
