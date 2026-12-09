#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""PG-3 qualification: native engine/SDK parity, storage bounds and recovery.
Uses only a disposable database. Includes the complete PG-3 gate; PG-4 host helpers and PG-6 operations are separate.
"""
from check_postgres_foundation import main

if __name__ == '__main__':
    main(store=True, engine=True)
