#!/usr/bin/env python3
"""PG-3 engine integration: ownership shutdown/restart and PostgreSQL SDK tests.
Uses only a disposable database. This is not the final PG-3 full-parity gate.
"""
from check_postgres_foundation import main

if __name__ == '__main__':
    main(store=True, engine=True)
