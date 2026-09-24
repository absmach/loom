-- Offline administration only. This schema is not part of runtime storage.
CREATE SCHEMA loom_stage;
REVOKE ALL ON SCHEMA loom_stage FROM PUBLIC;
CREATE TABLE loom_stage.version (
  version integer PRIMARY KEY CHECK(version=1), checksum text NOT NULL, catalog_checksum text NOT NULL
);
CREATE TABLE loom_stage.bundle (
  singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
  migration_id bytea NOT NULL UNIQUE CHECK(octet_length(migration_id) BETWEEN 1 AND 256),
  manifest_sha256 bytea NOT NULL CHECK(octet_length(manifest_sha256)=64),
  manifest bytea NOT NULL CHECK(octet_length(manifest) BETWEEN 1 AND 8388608),
  staged_chunks integer NOT NULL DEFAULT 0 CHECK(staged_chunks>=0),
  staged_rows bigint NOT NULL DEFAULT 0 CHECK(staged_rows>=0),
  staged_bytes bigint NOT NULL DEFAULT 0 CHECK(staged_bytes>=0)
);
CREATE TABLE loom_stage.chunks (
  chunk_number integer PRIMARY KEY CHECK(chunk_number BETWEEN 0 AND 99999),
  singleton boolean NOT NULL DEFAULT true REFERENCES loom_stage.bundle CHECK(singleton),
  digest bytea NOT NULL CHECK(octet_length(digest)=64),
  row_count integer NOT NULL CHECK(row_count BETWEEN 1 AND 128),
  byte_count integer NOT NULL CHECK(byte_count BETWEEN 1 AND 67108864)
);
CREATE TABLE loom_stage.rows (
  chunk_number integer NOT NULL REFERENCES loom_stage.chunks,
  row_number integer NOT NULL CHECK(row_number BETWEEN 0 AND 127),
  payload bytea NOT NULL CHECK(octet_length(payload) BETWEEN 1 AND 67108864),
  PRIMARY KEY(chunk_number,row_number)
);
REVOKE ALL ON ALL TABLES IN SCHEMA loom_stage FROM PUBLIC;
