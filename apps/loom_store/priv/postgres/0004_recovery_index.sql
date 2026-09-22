-- Startup keyset traversal excludes terminal retained history.
CREATE INDEX workflows_recovery ON loom.workflows(instance_id,workflow_id)
WHERE status IN ('active','cancelling');
