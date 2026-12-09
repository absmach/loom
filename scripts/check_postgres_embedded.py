#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Qualify two-instance embedded hosts and fresh consumers on disposable PostgreSQL."""
from check_postgres_foundation import main

if __name__ == '__main__':
    main(embedded=True)
