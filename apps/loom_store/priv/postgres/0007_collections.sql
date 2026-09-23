-- Accumulated native collections have independent bounded payloads. Parent
-- markers and children are committed together; pre-v7 inline rows stay readable.
CREATE TABLE loom.task_history (
    instance_id bytea NOT NULL,
    task_id bytea NOT NULL,
    ordinal bigint NOT NULL CHECK (ordinal > 0),
    payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304),
    PRIMARY KEY (instance_id, task_id, ordinal),
    FOREIGN KEY (instance_id, task_id) REFERENCES loom.tasks(instance_id, task_id) ON DELETE CASCADE
);
CREATE TABLE loom.workflow_commands (
    instance_id bytea NOT NULL,
    workflow_id bytea NOT NULL,
    command_id bytea NOT NULL,
    payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304),
    PRIMARY KEY (instance_id, workflow_id, command_id),
    FOREIGN KEY (instance_id, workflow_id) REFERENCES loom.workflows(instance_id, workflow_id) ON DELETE CASCADE
);
-- A superseded attempt may retain input, current result and its frozen retry
-- certificate simultaneously. Split result fields when their aggregate no
-- longer fits, retaining ordinary small attempt rows inline.
CREATE TABLE loom.attempt_fields (
    instance_id bytea NOT NULL,
    attempt_id bytea NOT NULL,
    field_key bytea NOT NULL,
    payload bytea NOT NULL CHECK (octet_length(payload) <= 4194304),
    PRIMARY KEY (instance_id, attempt_id, field_key),
    FOREIGN KEY (instance_id, attempt_id) REFERENCES loom.attempts(instance_id, attempt_id) ON DELETE CASCADE
);
