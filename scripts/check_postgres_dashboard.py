#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Qualify the dashboard host against disposable PostgreSQL databases."""
from check_postgres_foundation import main

if __name__ == '__main__':
    main(dashboard=True)
