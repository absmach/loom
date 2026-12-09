#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""PG-2 conformance, concurrency, ownership and commit-uncertainty qualification.
Uses only the disposable databases/proxy created by the foundation runner.
"""
from check_postgres_foundation import main

if __name__ == '__main__':
    main(store=True)
