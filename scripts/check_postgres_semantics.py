#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Qualify read-only engine semantic preflight against disposable PostgreSQL."""
from check_postgres_foundation import main

if __name__ == '__main__':
    main(semantic=True)
