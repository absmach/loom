-- Offline migration completion; no change to the runtime schema version.
CREATE TABLE loom_stage.completion_version (version integer PRIMARY KEY CHECK(version=1), checksum text NOT NULL, catalog_checksum text NOT NULL);
CREATE TABLE loom_stage.host_chunks (
  chunk_number integer PRIMARY KEY REFERENCES loom_stage.chunks,
  digest bytea NOT NULL, row_count integer NOT NULL CHECK(row_count>=0)
);
CREATE TABLE loom_stage.completion (
  singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
  manifest_sha256 bytea NOT NULL, authority_sha256 bytea NOT NULL,
  receipt bytea NOT NULL, activated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE public.dashboard_host_drafts (
  operation_key bytea PRIMARY KEY CHECK(octet_length(operation_key)<=65536),
  output bytea NOT NULL CHECK(octet_length(output)<=4194304)
);
CREATE TABLE public.dashboard_host_submissions (
  operation_key bytea PRIMARY KEY CHECK(octet_length(operation_key)<=65536),
  binding bytea NOT NULL CHECK(octet_length(binding)=32),
  result bytea NOT NULL CHECK(octet_length(result)<=4194304)
);
CREATE TABLE public.dashboard_host_migration_settings (
  setting_key text PRIMARY KEY, payload bytea NOT NULL CHECK(octet_length(payload)<=4194304)
);
REVOKE ALL ON loom_stage.completion_version,loom_stage.host_chunks,loom_stage.completion,
  public.dashboard_host_drafts,public.dashboard_host_submissions,public.dashboard_host_migration_settings FROM PUBLIC;
