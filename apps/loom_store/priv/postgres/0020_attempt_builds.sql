-- The worker build that claimed a remote attempt, so bad-deploy recovery finds
-- the runs a build touched by index instead of listing the scope's runs.
-- loom_pg_builds_v20 backfills existing attempts.
ALTER TABLE loom.attempts ADD COLUMN worker_build bytea;
CREATE INDEX attempts_worker_build ON loom.attempts(instance_id,worker_build,workflow_id)
  WHERE worker_build IS NOT NULL;
