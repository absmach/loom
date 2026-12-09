#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""PG-4 first slice: PostgreSQL host receipts, atomic business writes and fences.
Creates a disposable database, tests lost COMMIT replies, then removes it.
"""
from check_postgres_foundation import main

if __name__ == '__main__':
    main(store=True, effects=True)
