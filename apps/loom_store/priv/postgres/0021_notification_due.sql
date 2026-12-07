-- When an undelivered notification is due, and whether it is Loom's own work (it
-- starts a failure handler or a compensation run), so that delivery takes what is
-- due instead of the first records by ID. Records that wait to be retried during
-- the upgrade are due at once. A payload writes binaries in base64: the atoms
-- below appear in it only as the record's type.
ALTER TABLE loom.notifications ADD COLUMN due_at_ms bigint,
  ADD COLUMN internal boolean NOT NULL DEFAULT false;
UPDATE loom.notifications SET due_at_ms=0,
  internal=position(convert_to('["a","run_failure_handler"]','UTF8') in payload)>0
    OR position(convert_to('["a","run_compensation"]','UTF8') in payload)>0
  WHERE status='pending';
CREATE INDEX notifications_due ON loom.notifications(instance_id,internal,due_at_ms,notification_id)
  WHERE due_at_ms IS NOT NULL;
