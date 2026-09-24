#!/usr/bin/env python3
"""Current hosts use PostgreSQL backup/restore qualification.
Legacy source restore is retained in check_pinned_legacy.py.
"""
from check_postgres_operations import main
if __name__ == '__main__':
    main()
