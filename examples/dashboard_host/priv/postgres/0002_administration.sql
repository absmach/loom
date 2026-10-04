-- Host-owned product configuration; no workflow payloads or authority in the browser.
BEGIN;
CREATE TABLE IF NOT EXISTS public.dashboard_host_workspaces (
  workspace_id text PRIMARY KEY,
  revision bigint NOT NULL DEFAULT 0,
  data jsonb NOT NULL CHECK (octet_length(data::text) <= 1048576)
);
CREATE TABLE IF NOT EXISTS public.dashboard_host_admin_commands (
  workspace_id text NOT NULL,
  command_id text NOT NULL,
  binding bytea NOT NULL,
  receipt jsonb NOT NULL,
  PRIMARY KEY (workspace_id, command_id)
);
CREATE TABLE IF NOT EXISTS public.dashboard_host_deliveries (
  webhook_id text NOT NULL,
  event_id text NOT NULL,
  workspace_id text NOT NULL,
  binding bytea NOT NULL,
  command bytea NOT NULL,
  status text NOT NULL,
  workflow_id text,
  received_at bigint NOT NULL,
  PRIMARY KEY (webhook_id, event_id)
);
CREATE INDEX IF NOT EXISTS dashboard_host_deliveries_recent
  ON public.dashboard_host_deliveries (workspace_id, received_at DESC);
GRANT SELECT, INSERT, UPDATE ON public.dashboard_host_workspaces,
  public.dashboard_host_admin_commands, public.dashboard_host_deliveries TO loom_runtime;
COMMIT;
