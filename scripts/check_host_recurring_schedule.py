#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Qualify recurring occurrences at both submission crash windows and full restore.

Uses four disposable local VMs and deterministic operations; no providers, live
preview data, network listener or user repositories are involved.
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / "examples/dashboard_host"


def main():
    with tempfile.TemporaryDirectory(prefix="loom-recurring-") as directory:
        env = dict(os.environ, MIX_ENV="dev", PHX_SERVER="false",
                   LOOM_STORAGE=os.environ.get("LOOM_STORAGE", "postgres"),
                   LOOM_PG_TEST_CONTAINER=os.environ["LOOM_PG_TEST_CONTAINER"])
        evidence = str(Path(directory) / "evidence.term")
        container = os.environ['LOOM_PG_TEST_CONTAINER']
        assert os.environ.get('LOOM_PG_DATABASE') == 'loom_pg4_dashboard_recurring'
        def sql(statement):
            subprocess.run(['docker','exec','-i',container,'psql','-U','loom_migrator',
                '-d','loom_pg4_dashboard_recurring','-v','ON_ERROR_STOP=1','-c',statement],check=True,stdout=subprocess.DEVNULL)
        for mode in ["intent", "ack", "backup", "restore"]:
            if mode == 'ack':
                sql("""CREATE FUNCTION public.fixture_ack_barrier() RETURNS trigger LANGUAGE plpgsql AS $$
                BEGIN IF NEW.occurrence_id=2 AND NEW.workflow_id IS NOT NULL THEN
                  PERFORM pg_sleep(60); RAISE EXCEPTION 'fixture acknowledgement interrupted';
                END IF; RETURN NEW; END $$;
                CREATE TRIGGER fixture_ack_barrier BEFORE INSERT OR UPDATE ON loom.schedule_occurrences
                FOR EACH ROW EXECUTE FUNCTION public.fixture_ack_barrier();""")
            if mode == 'restore':
                subprocess.run(['python3',str(ROOT/'scripts/postgres_native_snapshot.py'),'restore',evidence+'.backup'],env=env,check=True)
            try:
                subprocess.run(["mix", "run", "--no-start", "scripts/qualify_recurring_schedule.exs", mode, evidence],
                               cwd=HOST, env=env, check=True, timeout=90)
            finally:
                sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname=current_database() AND usename='loom_runtime';")
                if mode == 'ack':
                    sql('DROP TRIGGER fixture_ack_barrier ON loom.schedule_occurrences; DROP FUNCTION public.fixture_ack_barrier();')
    print(json.dumps({"result": "passed", "vms": 4, "abrupt_exits": 3,
                      "checks": ["automatic occurrence intent survives VM loss before submission",
                                 "coalesced missed slots retain their identity and cursor",
                                 "created workflow survives VM loss before occurrence acknowledgement",
                                 "revoked submit authority cannot replay already-created work",
                                 "manual trigger and administration receipt replay create no extra workflow",
                                 "pause, occurrence history and receipts survive full backup/restore",
                                 "restore returns to its recovery point and loses newer acknowledgements"]}))


if __name__ == "__main__":
    main()
