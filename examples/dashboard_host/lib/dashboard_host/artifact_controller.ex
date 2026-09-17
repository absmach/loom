defmodule DashboardHost.ArtifactController do
  use Phoenix.Controller, formats: [:html]

  def show(conn, params) do
    # Resolve authority from the current session, never from the link/query string.
    conn = put_resp_header(conn, "cache-control", "private, no-store")

    with "report.json" <- params["artifact"],
         {:ok, access} <- DashboardHost.Access.resolve(get_session(conn)),
         target <- %{
           workflow_id: params["workflow_id"],
           step_id: params["step_id"],
           attempt_id: params["attempt_id"]
         },
         {:ok, report} <- DashboardHost.Artifacts.fetch(access, target) do
      # Native JSON encoding preserves the protocol's :null representation.
      bytes = report |> :json.encode() |> IO.iodata_to_binary()

      send_download(conn, {:binary, bytes},
        filename: "execution-report.json",
        content_type: "application/json"
      )
    else
      _ -> send_resp(conn, 404, "Artifact unavailable")
    end
  end
end
