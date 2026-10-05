-- Account quotas cannot be multiplied by changing the resource component.
ALTER TABLE loom.workflows ADD COLUMN account_scope bytea;
CREATE INDEX workflows_account ON loom.workflows(instance_id,account_scope) WHERE account_scope IS NOT NULL;
-- Scoped lifecycle receipts, policies, archive manifests and imported accounting.
CREATE TABLE loom.lifecycle (
  instance_id bytea NOT NULL REFERENCES loom.instances,
  scope bytea NOT NULL, account_scope bytea, kind text NOT NULL, entry_id bytea NOT NULL,
  active boolean NOT NULL DEFAULT false,
  charge bigint CHECK(charge BETWEEN 0 AND 9007199254740991),
  codec_version smallint NOT NULL DEFAULT 1 CHECK(codec_version = 1),
  payload bytea NOT NULL CHECK(octet_length(payload) <= 4194304),
  PRIMARY KEY(instance_id,scope,kind,entry_id)
);
CREATE INDEX lifecycle_account ON loom.lifecycle(instance_id,account_scope,kind);
CREATE INDEX lifecycle_accounting ON loom.lifecycle(instance_id,scope,entry_id)
  WHERE kind='history' AND active;
-- Recovery authorities belong in an independently administered database/pool.
-- They deliberately do not reference engine instances or participate in restores.
CREATE TABLE loom.recovery_authorities (
  namespace bytea PRIMARY KEY, epoch bigint NOT NULL CHECK(epoch > 0),
  state text NOT NULL CHECK(state IN ('open','closed')),
  capacity bigint NOT NULL CHECK(capacity BETWEEN 1 AND 1000000)
);
CREATE TABLE loom.recovery_submissions (
  namespace bytea NOT NULL REFERENCES loom.recovery_authorities,
  workflow_id bytea NOT NULL, digest bytea NOT NULL, epoch bigint NOT NULL,
  PRIMARY KEY(namespace,workflow_id)
);
CREATE TABLE loom.recovery_commands (
  namespace bytea NOT NULL REFERENCES loom.recovery_authorities,
  command_id bytea NOT NULL, digest bytea NOT NULL, payload bytea NOT NULL,
  PRIMARY KEY(namespace,command_id)
);
