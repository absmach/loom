-- Durable sub-step journal for journaled operations. Entries outlive attempts:
-- a later attempt of the same step reuses completed entries instead of
-- repeating their effects. Stop all old coordinators before applying.
CREATE TABLE loom.journal_entries (
  instance_id bytea NOT NULL, workflow_id bytea NOT NULL, task_id bytea NOT NULL,
  entry_key bytea NOT NULL, status text NOT NULL,
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304),
  PRIMARY KEY(instance_id,workflow_id,task_id,entry_key),
  FOREIGN KEY(instance_id,workflow_id) REFERENCES loom.workflows(instance_id,workflow_id)
);
