#!/bin/sh
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

set -eu
# The runtime role's password: LOOM_PG_RUNTIME_PASSWORD, or the file that
# LOOM_PG_RUNTIME_PASSWORD_FILE names (Docker and Kubernetes secrets), as the
# server reads LOOM_PG_PASSWORD_FILE: trailing newlines are not part of it.
if [ -n "${LOOM_PG_RUNTIME_PASSWORD_FILE:-}" ]; then
    if [ -n "${LOOM_PG_RUNTIME_PASSWORD:-}" ]; then
        echo "loom init: set LOOM_PG_RUNTIME_PASSWORD or LOOM_PG_RUNTIME_PASSWORD_FILE, not both" >&2
        exit 1
    fi
    if [ ! -r "$LOOM_PG_RUNTIME_PASSWORD_FILE" ]; then
        echo "loom init: LOOM_PG_RUNTIME_PASSWORD_FILE: $LOOM_PG_RUNTIME_PASSWORD_FILE cannot be read" >&2
        exit 1
    fi
    LOOM_PG_RUNTIME_PASSWORD="$(cat "$LOOM_PG_RUNTIME_PASSWORD_FILE")"
fi
if [ -z "${LOOM_PG_RUNTIME_PASSWORD:-}" ]; then
    echo "loom init: set LOOM_PG_RUNTIME_PASSWORD or LOOM_PG_RUNTIME_PASSWORD_FILE" >&2
    exit 1
fi
export LOOM_PG_RUNTIME_PASSWORD
# Values enter psql via quoted variables; never interpolate a password into SQL.
psql --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" --set=ON_ERROR_STOP=1 <<'SQL'
\getenv runtime_password LOOM_PG_RUNTIME_PASSWORD
\getenv database POSTGRES_DB
CREATE ROLE loom_runtime LOGIN PASSWORD :'runtime_password' NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
REVOKE TEMPORARY ON DATABASE :"database" FROM PUBLIC;
SQL
