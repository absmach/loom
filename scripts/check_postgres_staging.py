#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Qualify inactive-target archive staging and replay on disposable PostgreSQL."""
from check_postgres_foundation import main

if __name__ == '__main__':
    main(staging=True)
