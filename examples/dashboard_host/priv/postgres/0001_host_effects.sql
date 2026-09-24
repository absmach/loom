-- Apply once with the migration role, after Loom migrations, before host startup.
BEGIN;
CREATE TABLE public.dashboard_host_drafts (
  operation_key bytea PRIMARY KEY CHECK (octet_length(operation_key) <= 65536),
  output bytea NOT NULL CHECK (octet_length(output) <= 4194304)
);
CREATE TABLE public.dashboard_host_submissions (
  operation_key bytea PRIMARY KEY CHECK (octet_length(operation_key) <= 65536),
  binding bytea NOT NULL CHECK (octet_length(binding) = 32),
  result bytea NOT NULL CHECK (octet_length(result) <= 4194304)
);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.dashboard_host_drafts,
  public.dashboard_host_submissions TO loom_runtime;
COMMIT;
