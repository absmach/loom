-- Compatibility fence: older coordinators interpret every cron cursor as UTC.
-- Offset periods are stored in the existing lossless schedule payload; no rewrite.
-- Stop all old coordinators before applying this forward-only migration.
SELECT 1;
