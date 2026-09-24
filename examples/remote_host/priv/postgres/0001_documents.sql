-- Host-owned business state. Apply explicitly with a migration role before boot.
CREATE TABLE public.remote_host_documents (
  operation_key bytea PRIMARY KEY CHECK (octet_length(operation_key) <= 65536),
  write_count bigint NOT NULL CHECK (write_count > 0),
  draft text NOT NULL CHECK (octet_length(draft) <= 4096)
);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.remote_host_documents TO loom_runtime;
