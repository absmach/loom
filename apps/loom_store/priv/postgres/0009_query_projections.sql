-- Compact read projections are updated atomically with authoritative records.
-- Existing rows fall back to the original payload until their next normal write.
ALTER TABLE loom.workflows ADD COLUMN query_payload bytea
    CHECK (octet_length(query_payload) <= 4194304);
ALTER TABLE loom.attempts ADD COLUMN query_payload bytea
    CHECK (octet_length(query_payload) <= 4194304);
