-- Native child budget trees, stable call accounting and resource fence floors.
ALTER TABLE loom.workflows ADD COLUMN parent_workflow_id bytea;
ALTER TABLE loom.workflows ADD FOREIGN KEY (instance_id,parent_workflow_id)
  REFERENCES loom.workflows(instance_id,workflow_id);
CREATE INDEX workflows_parent ON loom.workflows(instance_id,parent_workflow_id)
  WHERE parent_workflow_id IS NOT NULL;
CREATE TABLE loom.usage_calls (
  instance_id bytea NOT NULL, scope bytea NOT NULL, call_id bytea NOT NULL,
  workflow_id bytea NOT NULL, attempt_id bytea NOT NULL,
  token_charge bigint NOT NULL CHECK(token_charge BETWEEN 0 AND 9007199254740991),
  codec_version smallint NOT NULL DEFAULT 1 CHECK(codec_version = 1),
  payload bytea NOT NULL CHECK(octet_length(payload) <= 4194304),
  PRIMARY KEY(instance_id,scope,call_id),
  FOREIGN KEY(instance_id,workflow_id,attempt_id)
    REFERENCES loom.attempts(instance_id,workflow_id,attempt_id)
);
CREATE INDEX usage_calls_attempt ON loom.usage_calls(instance_id,attempt_id);
CREATE INDEX usage_calls_workflow ON loom.usage_calls(instance_id,workflow_id);
CREATE TABLE loom.resource_leases (
  instance_id bytea NOT NULL REFERENCES loom.instances, scope bytea NOT NULL,
  resource_id bytea NOT NULL, fence bigint NOT NULL CHECK(fence BETWEEN 1 AND 9007199254740991),
  codec_version smallint NOT NULL DEFAULT 1 CHECK(codec_version = 1),
  payload bytea NOT NULL CHECK(octet_length(payload) <= 4194304),
  PRIMARY KEY(instance_id,scope,resource_id)
);
CREATE TABLE loom.lease_commands (
  instance_id bytea NOT NULL REFERENCES loom.instances, scope bytea NOT NULL,
  command_id bytea NOT NULL,
  codec_version smallint NOT NULL DEFAULT 1 CHECK(codec_version = 1),
  payload bytea NOT NULL CHECK(octet_length(payload) <= 4194304),
  PRIMARY KEY(instance_id,scope,command_id)
);
