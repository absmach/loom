# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Guide do
  @moduledoc "Bundled user handbook, served through the host's dashboard browser pipeline."
  @behaviour Plug
  import Plug.Conn

  @assets ~w(guide.css guide.js mark.svg system.svg workspaces.svg run-anatomy.svg reading-a-run.svg evidence.svg recovery.svg capacity.svg scheduling.svg)

  @impl true
  def init(action), do: action

  @impl true
  def call(conn, :index) do
    conn = fetch_query_params(conn)
    base = conn.private |> Map.fetch!(:loom_guide_base) |> String.trim_trailing("/")
    query = workspace(conn.query_params)

    page =
      guide_file("index.html")
      |> File.read!()
      |> String.replace("{{guide_base}}", escape(base <> "/guide"))
      |> String.replace(
        "{{dashboard_home}}",
        escape(Loom.Dashboard.Live.path(base <> "/", query))
      )

    conn
    |> secure()
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_content_type("text/html")
    |> send_resp(200, page)
  end

  def call(%{method: method, path_params: %{"asset" => asset}} = conn, :asset)
      when asset in @assets and method in ["GET", "HEAD"] do
    type =
      case Path.extname(asset) do
        ".css" -> "text/css"
        ".js" -> "text/javascript"
        ".svg" -> "image/svg+xml"
      end

    conn
    |> secure()
    # Like Plug.Static, these allowlisted files contain no session/account data.
    # Keep host authentication, but exempt static GET/HEAD assets from Plug's
    # response-time JavaScript CSRF check (which rejects ordinary script tags).
    |> put_private(:plug_skip_csrf_protection, true)
    |> put_resp_header("cache-control", "public, max-age=0, must-revalidate")
    |> put_resp_content_type(type)
    |> send_file(200, guide_file(asset))
  end

  def call(conn, _), do: conn |> secure() |> send_resp(404, "Not found")

  def path(base, params, chapter \\ nil) do
    url = Loom.Dashboard.Live.path(String.trim_trailing(base, "/") <> "/guide", workspace(params))
    if chapter, do: url <> "#" <> chapter, else: url
  end

  def chapter(:index, %{"view" => "usage"}), do: "usage-and-budgets"
  def chapter(:index, _), do: "finding-your-way-around"
  def chapter(:overview, _), do: "a-daily-operating-routine"
  def chapter(:workflows, _), do: "workflows-runs-steps-and-attempts"
  def chapter(:show, %{"tab" => "usage"}), do: "usage-and-budgets"
  def chapter(:show, %{"tab" => "output"}), do: "outputs-and-evidence"
  def chapter(:show, _), do: "reading-a-run"
  def chapter(:attention, _), do: "needs-attention"
  def chapter(:execution, %{"resource_tab" => "capacity"}), do: "capacity-and-limits"
  def chapter(:execution, _), do: "agents-workers-and-sandboxes"

  def chapter(action, _) when action in [:scheduled, :schedules],
    do: "scheduled-runs-and-cron-jobs"

  def chapter(:webhooks, _), do: "webhooks-and-incoming-events"
  def chapter(action, _) when action in [:events, :sessions], do: "sessions-and-events"
  def chapter(action, _) when action in [:settings, :organization], do: "settings-and-access"
  def chapter(:storage, _), do: "storage-and-retention"
  def chapter(_, _), do: "the-big-picture"

  defp workspace(%{"workspace" => id}) when is_binary(id) and byte_size(id) in 1..64 do
    if Regex.match?(~r/\A[a-zA-Z0-9_-]+\z/, id), do: %{"workspace" => id}, else: %{}
  end

  defp workspace(_), do: %{}
  defp escape(value), do: value |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
  defp guide_file(name), do: Path.join([:code.priv_dir(:loom_dashboard), "guide", name])

  defp secure(conn) do
    conn
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("referrer-policy", "same-origin")
    |> put_resp_header(
      "content-security-policy",
      "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; base-uri 'none'; frame-ancestors 'self'; form-action 'self'"
    )
  end
end
