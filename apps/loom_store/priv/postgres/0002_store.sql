-- Additive migration: never change the checksummed foundation migration.
-- Surrogate lock identities are NOT event/counter sequence values.
ALTER TABLE loom.instances ADD COLUMN owner_lock_id integer GENERATED ALWAYS AS IDENTITY UNIQUE;
ALTER TABLE loom.instances ADD COLUMN owner_backend_pid integer;
ALTER TABLE loom.instances ADD CONSTRAINT owner_lock_positive CHECK(owner_lock_id > 0);
-- Missing legacy projection fields remain unknown instead of fabricating values.
ALTER TABLE loom.workflows ALTER COLUMN scope DROP NOT NULL;
ALTER TABLE loom.workflows ALTER COLUMN created_at_ms DROP NOT NULL;
ALTER TABLE loom.workflows ALTER COLUMN name DROP NOT NULL;
ALTER TABLE loom.attempts ALTER COLUMN task_id DROP NOT NULL;
ALTER TABLE loom.events ALTER COLUMN at_ms DROP NOT NULL;
ALTER TABLE loom.workflow_schedules ALTER COLUMN next_due_at_ms DROP NOT NULL;
ALTER TABLE loom.bulk_commands ALTER COLUMN actor_id DROP NOT NULL;
ALTER TABLE loom.bulk_commands ALTER COLUMN digest DROP NOT NULL;
CREATE INDEX workflows_finish_status ON loom.workflows(instance_id,scope,status,finished_at_ms,workflow_id);
-- Bulk keys already bind scope in their native identity; preserve global instance lookup.
ALTER TABLE loom.bulk_commands ADD CONSTRAINT bulk_native_identity UNIQUE(instance_id,command_id);
