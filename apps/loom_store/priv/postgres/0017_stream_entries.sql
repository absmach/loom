-- Durable, ordered per-run output stream (progress, tokens) read by applications
-- with a resumable sequence cursor. Stop all old coordinators before applying.
CREATE TABLE loom.stream_entries (
  instance_id bytea NOT NULL, workflow_id bytea NOT NULL,
  sequence bigint NOT NULL CHECK (sequence > 0),
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304),
  PRIMARY KEY(instance_id,workflow_id,sequence),
  FOREIGN KEY(instance_id,workflow_id) REFERENCES loom.workflows(instance_id,workflow_id)
);
