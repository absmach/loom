-- Per-run facts the event feed and scheduled-run discovery filter on, so they
-- read runs without decoding their records: the event history floor (above 0:
-- older events were removed), whether the run was archived, and whether it ever
-- had a retry schedule. loom_pg_discovery_v19 backfills existing runs.
ALTER TABLE loom.workflows
  ADD COLUMN history_floor bigint NOT NULL DEFAULT 0 CHECK (history_floor >= 0),
  ADD COLUMN archived boolean NOT NULL DEFAULT false,
  ADD COLUMN retry_scheduled boolean NOT NULL DEFAULT false;
