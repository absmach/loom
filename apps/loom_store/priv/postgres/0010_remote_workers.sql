-- Schema 10: remote admission/discovery without hydrating historical attempts.
ALTER TABLE loom.attempts ADD COLUMN remote_worker boolean NOT NULL DEFAULT false;
CREATE INDEX attempts_remote_pending ON loom.attempts(instance_id,attempt_id)
  WHERE remote_worker AND status = 'running';
CREATE INDEX attempts_remote_held ON loom.attempts(instance_id)
  WHERE remote_worker AND capacity_held;
