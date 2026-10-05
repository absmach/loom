-- No earlier release supported pooled attempts; existing rows are unpooled.
ALTER TABLE loom.attempts ADD COLUMN pool_name bytea;
ALTER TABLE loom.attempts ADD COLUMN pool_pending boolean NOT NULL DEFAULT false;
ALTER TABLE loom.attempts ADD COLUMN pool_held boolean NOT NULL DEFAULT false;
CREATE INDEX attempts_pool_active ON loom.attempts(instance_id,pool_name,attempt_id)
  WHERE pool_pending OR pool_held;
ALTER TABLE loom.attempts ADD COLUMN runtime_session_id bytea;
CREATE UNIQUE INDEX attempts_runtime_session ON loom.attempts(instance_id,runtime_session_id)
  WHERE runtime_session_id IS NOT NULL;
