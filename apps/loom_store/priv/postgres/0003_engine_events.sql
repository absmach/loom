-- Engine operational events use the instance event ID; workflow events carry
-- a separate workflow revision. Those two number domains can overlap. Native
-- identity is (instance_id,event_id), not (instance_id,workflow_id,sequence).
ALTER TABLE loom.events DROP CONSTRAINT events_instance_id_workflow_id_sequence_key;
CREATE INDEX events_workflow ON loom.events(instance_id,workflow_id,event_id);
