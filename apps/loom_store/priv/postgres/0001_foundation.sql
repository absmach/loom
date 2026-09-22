-- PostgreSQL schema 1. Workflow activation/SQL CRUD are PG-2/3, not PG-1.
-- All IDs and canonical scope bytes are opaque bytea, including embedded NUL.
CREATE TABLE loom.instances (
  instance_id bytea PRIMARY KEY CHECK (octet_length(instance_id) BETWEEN 1 AND 256),
  activation text NOT NULL CHECK (activation IN ('importing','ready')),
  owner_epoch bigint NOT NULL DEFAULT 0 CHECK (owner_epoch >= 0),
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304)
);
CREATE TABLE loom.counters (
  instance_id bytea NOT NULL REFERENCES loom.instances,
  counter_key bytea NOT NULL, value bigint NOT NULL CHECK (value BETWEEN 0 AND 9007199254740991),
  PRIMARY KEY (instance_id,counter_key)
);
CREATE TABLE loom.workflows (
  instance_id bytea NOT NULL REFERENCES loom.instances,
  workflow_id bytea NOT NULL, scope bytea NOT NULL,
  status text NOT NULL, revision bigint NOT NULL CHECK (revision >= 0),
  created_at_ms bigint NOT NULL, finished_at_ms bigint,
  next_due_at_ms bigint, name bytea NOT NULL,
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304),
  PRIMARY KEY (instance_id,workflow_id),
  UNIQUE (instance_id,scope,workflow_id)
);
CREATE INDEX workflows_created ON loom.workflows (instance_id,scope,created_at_ms DESC,workflow_id DESC);
CREATE INDEX workflows_finished ON loom.workflows (instance_id,scope,finished_at_ms,workflow_id) WHERE finished_at_ms IS NOT NULL;
CREATE INDEX workflows_due ON loom.workflows (instance_id,next_due_at_ms,workflow_id) WHERE next_due_at_ms IS NOT NULL;
CREATE TABLE loom.tasks (
  instance_id bytea NOT NULL, workflow_id bytea NOT NULL, task_id bytea NOT NULL,
  status text NOT NULL, codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304),
  PRIMARY KEY (instance_id,task_id), UNIQUE(instance_id,workflow_id,task_id),
  FOREIGN KEY (instance_id,workflow_id) REFERENCES loom.workflows
);
CREATE TABLE loom.attempts (
  instance_id bytea NOT NULL, workflow_id bytea NOT NULL, task_id bytea NOT NULL,
  attempt_id bytea NOT NULL, attempt_number integer NOT NULL CHECK (attempt_number > 0),
  status text NOT NULL, queued_at_ms bigint, started_at_ms bigint, finished_at_ms bigint,
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304),
  PRIMARY KEY (instance_id,attempt_id), UNIQUE(instance_id,workflow_id,attempt_id),
  FOREIGN KEY (instance_id,workflow_id,task_id) REFERENCES loom.tasks(instance_id,workflow_id,task_id)
);
CREATE INDEX attempts_workflow ON loom.attempts (instance_id,workflow_id,attempt_id);
CREATE INDEX attempts_task ON loom.attempts (instance_id,task_id,attempt_number DESC,attempt_id);
CREATE TABLE loom.events (
  instance_id bytea NOT NULL, event_id bigint NOT NULL CHECK(event_id > 0),
  workflow_id bytea NOT NULL, sequence bigint NOT NULL CHECK(sequence > 0),
  event_type text NOT NULL, at_ms bigint NOT NULL,
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304),
  PRIMARY KEY(instance_id,event_id), UNIQUE(instance_id,workflow_id,sequence),
  FOREIGN KEY(instance_id,workflow_id) REFERENCES loom.workflows
);
CREATE TABLE loom.activity (
  instance_id bytea NOT NULL, workflow_id bytea NOT NULL, attempt_id bytea NOT NULL,
  next_sequence bigint NOT NULL CHECK(next_sequence >= 1), report_revision integer NOT NULL CHECK(report_revision BETWEEN 0 AND 32),
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304),
  PRIMARY KEY(instance_id,attempt_id),
  FOREIGN KEY(instance_id,workflow_id,attempt_id) REFERENCES loom.attempts(instance_id,workflow_id,attempt_id)
);
CREATE TABLE loom.cost_ledger (
  instance_id bytea NOT NULL REFERENCES loom.instances, entry_id bytea NOT NULL,
  workflow_id bytea NOT NULL, codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304), PRIMARY KEY(instance_id,entry_id),
  FOREIGN KEY(instance_id,workflow_id) REFERENCES loom.workflows
);
CREATE INDEX costs_workflow ON loom.cost_ledger(instance_id,workflow_id);
CREATE TABLE loom.bulk_commands (
  instance_id bytea NOT NULL REFERENCES loom.instances, scope bytea NOT NULL, command_id bytea NOT NULL,
  actor_id bytea NOT NULL, digest bytea NOT NULL,
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304), PRIMARY KEY(instance_id,scope,command_id)
);
CREATE TABLE loom.capacity_controls (
  instance_id bytea NOT NULL REFERENCES loom.instances, control_key bytea NOT NULL,
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304), PRIMARY KEY(instance_id,control_key)
);
CREATE TABLE loom.workflow_schedules (
  instance_id bytea NOT NULL REFERENCES loom.instances, scope bytea NOT NULL, schedule_id bytea NOT NULL,
  revision bigint NOT NULL CHECK(revision >= 0), enabled boolean NOT NULL, next_due_at_ms bigint NOT NULL,
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304), PRIMARY KEY(instance_id,scope,schedule_id)
);
CREATE INDEX schedules_due ON loom.workflow_schedules(instance_id,next_due_at_ms,schedule_id) WHERE enabled;
CREATE TABLE loom.schedule_commands (
  instance_id bytea NOT NULL REFERENCES loom.instances, scope bytea NOT NULL, command_id bytea NOT NULL,
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304), PRIMARY KEY(instance_id,scope,command_id)
);
CREATE TABLE loom.schedule_occurrences (
  instance_id bytea NOT NULL, scope bytea NOT NULL, schedule_id bytea NOT NULL, occurrence_id bigint NOT NULL,
  workflow_id bytea, codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304),
  PRIMARY KEY(instance_id,scope,schedule_id,occurrence_id),
  FOREIGN KEY(instance_id,scope,schedule_id) REFERENCES loom.workflow_schedules,
  FOREIGN KEY(instance_id,scope,workflow_id) REFERENCES loom.workflows(instance_id,scope,workflow_id)
);
CREATE TABLE loom.notifications (
  instance_id bytea NOT NULL, notification_id bytea NOT NULL, workflow_id bytea NOT NULL, status text NOT NULL,
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304), PRIMARY KEY(instance_id,notification_id),
  FOREIGN KEY(instance_id,workflow_id) REFERENCES loom.workflows
);
CREATE INDEX notifications_workflow ON loom.notifications(instance_id,workflow_id);
-- Host helpers intentionally have their own namespaces/database boundary.
CREATE TABLE loom.effect_namespaces (
  namespace bytea PRIMARY KEY, capacity integer NOT NULL CHECK(capacity > 0),
  retained_count integer NOT NULL CHECK(retained_count BETWEEN 0 AND capacity)
);
CREATE TABLE loom.effects (
  namespace bytea NOT NULL REFERENCES loom.effect_namespaces, operation_key bytea NOT NULL,
  binding bytea NOT NULL, state text NOT NULL,
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304), PRIMARY KEY(namespace,operation_key)
);
CREATE TABLE loom.outbox_namespaces (
  namespace bytea PRIMARY KEY, capacity integer NOT NULL CHECK(capacity > 0),
  retained_count integer NOT NULL CHECK(retained_count BETWEEN 0 AND capacity),
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1), payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304)
);
CREATE TABLE loom.outbox (
  namespace bytea NOT NULL REFERENCES loom.outbox_namespaces, operation_key bytea NOT NULL,
  binding bytea NOT NULL, state text NOT NULL, next_due_at_ms bigint, claim_expires_at_ms bigint,
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304), PRIMARY KEY(namespace,operation_key)
);
CREATE INDEX outbox_due ON loom.outbox(namespace,next_due_at_ms,operation_key) WHERE next_due_at_ms IS NOT NULL;
CREATE TABLE loom.import_receipts (
  instance_id bytea NOT NULL REFERENCES loom.instances, migration_id bytea NOT NULL,
  source_digest bytea NOT NULL, state text NOT NULL CHECK(state IN ('importing','verified','activated')),
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1), payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304),
  PRIMARY KEY(instance_id,migration_id)
);
CREATE TABLE loom.import_chunks (
  instance_id bytea NOT NULL, migration_id bytea NOT NULL, chunk_number integer NOT NULL CHECK(chunk_number >= 0),
  digest bytea NOT NULL, row_count bigint NOT NULL CHECK(row_count >= 0),
  PRIMARY KEY(instance_id,migration_id,chunk_number),
  FOREIGN KEY(instance_id,migration_id) REFERENCES loom.import_receipts
);
