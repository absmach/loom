-- This table is authoritative only in the independently administered recovery DB.
-- Scope tombstones never expire or reset with the engine database.
CREATE TABLE loom.recovery_retired_scopes (
  namespace bytea NOT NULL REFERENCES loom.recovery_authorities,
  scope bytea NOT NULL, command_id bytea NOT NULL, receipt bytea NOT NULL,
  PRIMARY KEY(namespace,scope)
);
