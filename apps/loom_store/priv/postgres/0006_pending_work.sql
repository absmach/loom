-- Existing workflows.next_due_at_ms/workflows_due now project scheduled retries.
-- The versioned backfill fills every existing workflow/attempt in this transaction.
ALTER TABLE loom.attempts ADD COLUMN reconciliation_pending boolean;
CREATE INDEX attempts_reconciliation ON loom.attempts(instance_id,attempt_id)
WHERE reconciliation_pending;
