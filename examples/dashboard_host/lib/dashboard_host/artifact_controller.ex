defmodule DashboardHost.ArtifactController do
  use Phoenix.Controller, formats: [:html]

  def show(conn, params) do
    # Resolve the opaque selector through the current host catalog and session.
    conn = put_resp_header(conn, "cache-control", "private, no-store")

    with "report.json" <- params["artifact"],
         {_, {:ok, access}} <-
           Loom.Dashboard.Access.load(
             DashboardHost.Access,
             get_session(conn),
             params["workspace"]
           ),
         target <- %{
           workflow_id: params["workflow_id"],
           step_id: params["step_id"],
           attempt_id: params["attempt_id"]
         },
         {:ok, artifact} <- DashboardHost.Artifacts.download(access, target) do
      conn = put_resp_header(conn, "x-content-sha256", artifact.sha256)

      send_download(conn, {:binary, artifact.bytes},
        filename: "execution-report.json",
        content_type: "application/json"
      )
    else
      _ -> send_resp(conn, 404, "Artifact unavailable")
    end
  end
end
