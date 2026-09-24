-- Additive offline-only extension; 0001 and core schema 8 remain immutable.
CREATE TABLE loom_stage.projection_version (
  version integer PRIMARY KEY CHECK(version=1), checksum text NOT NULL
);
CREATE TABLE loom_stage.projection_chunks (
  phase text NOT NULL,
  chunk_number integer NOT NULL REFERENCES loom_stage.chunks,
  digest bytea NOT NULL CHECK(octet_length(digest)=64),
  row_count integer NOT NULL CHECK(row_count>=0),
  PRIMARY KEY(phase,chunk_number)
);
REVOKE ALL ON loom_stage.projection_version, loom_stage.projection_chunks FROM PUBLIC;
