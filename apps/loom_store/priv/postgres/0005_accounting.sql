-- Derived fields are backfilled by loom_pg_accounting_v5 within this migration's
-- transaction before capacity_held becomes NOT NULL and the version is committed.
ALTER TABLE loom.attempts ADD COLUMN charge_microunits bigint CHECK (charge_microunits >= 0);
ALTER TABLE loom.attempts ADD COLUMN capacity_held boolean;
CREATE INDEX attempts_held ON loom.attempts(instance_id,attempt_id) WHERE capacity_held;
CREATE INDEX attempts_accounting ON loom.attempts(instance_id,workflow_id) INCLUDE(charge_microunits);
CREATE TABLE loom.usage_correction_refs (
  instance_id bytea NOT NULL,
  receipt_ref bytea NOT NULL,
  attempt_id bytea NOT NULL,
  PRIMARY KEY(instance_id,receipt_ref,attempt_id),
  FOREIGN KEY(instance_id,attempt_id) REFERENCES loom.attempts ON DELETE CASCADE
);
CREATE INDEX correction_refs_attempt ON loom.usage_correction_refs(instance_id,attempt_id);
