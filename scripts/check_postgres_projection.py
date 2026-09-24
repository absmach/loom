#!/usr/bin/env python3
"""Qualify inactive native projection with real PostgreSQL and a disposable archive."""
from check_postgres_foundation import main

if __name__ == '__main__':
    main(projection=True)
