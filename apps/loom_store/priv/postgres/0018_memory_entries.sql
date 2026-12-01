-- Keyed durable state ("agent memory"): JSON values per scope in named stores,
-- listed by key prefix and expired by an optional deadline. memory_key '' holds
-- the store's revision counter. Stop all old coordinators before applying.
CREATE TABLE loom.memory_entries (
  instance_id bytea NOT NULL, scope bytea NOT NULL,
  store text COLLATE "C" NOT NULL, memory_key text COLLATE "C" NOT NULL,
  expires_at_ms bigint,
  codec_version smallint NOT NULL DEFAULT 1 CHECK (codec_version = 1),
  payload bytea NOT NULL CHECK (octet_length(payload) <= 1048576),
  PRIMARY KEY(instance_id,scope,store,memory_key)
);
CREATE INDEX memory_entries_expiry ON loom.memory_entries(instance_id,expires_at_ms) WHERE expires_at_ms IS NOT NULL;
