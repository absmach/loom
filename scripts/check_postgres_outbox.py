#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""PG-4 outbox qualification with separate disposable sender/receiver databases."""
from check_postgres_foundation import main

if __name__ == '__main__':
    main(store=True, effects=True, outbox=True)
