#!/usr/bin/env python3
"""PG-5 isolated end-to-end migration qualification."""
from check_postgres_foundation import main

if __name__ == '__main__':
    main(migration=True)
