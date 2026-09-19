defmodule DashboardHost.ArtifactTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Plug.Conn, only: [get_resp_header: 2]
  @endpoint DashboardHost.Endpoint

  defp fixture do
    {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit("Artifact fixture", "wait", 0)

    {:ok, %{steps: [draft, review | _]}} =
      Loom.Testing.await_status(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        id,
        :waiting_for_approval
      )

    target = %{workflow_id: id, step_id: "draft", attempt_id: hd(draft.attempts).attempt_id}
    {target, hd(review.attempts).attempt_id}
  end

  test "attempt links download a scoped host report and survive reconnect" do
    {target, _} = fixture()
    url = "/loom/runs/#{target.workflow_id}?attempt=#{target.attempt_id}&step=draft"
    report_path = DashboardHost.Artifacts.path(target) <> "?workspace=studio"
    {:ok, view, _} = live(build_conn(), url)
    assert has_element?(view, "#attempt-artifacts a[href='#{report_path}']", "Execution report")
    conn = get(build_conn(), report_path)
    report = conn |> response(200) |> Jason.decode!()
    assert report["workflow_id"] == target.workflow_id
    assert report["step_id"] == "draft"
    assert report["attempt_id"] == target.attempt_id
    assert report["output"]["version"] == "draft-v1"
    refute Map.has_key?(report, "input")
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert hd(get_resp_header(conn, "content-disposition")) =~ "attachment;"
    assert hd(get_resp_header(conn, "content-type")) =~ "application/json"
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    GenServer.stop(view.pid, :normal)
    {:ok, reconnected, _} = live(build_conn(), url)
    assert has_element?(reconnected, "#attempt-artifacts a[href='#{report_path}']")
    render_patch(reconnected, "/loom/runs/#{target.workflow_id}?step=accept")
    refute has_element?(reconnected, "#attempt-artifacts")
  end

  test "download URLs bind workflow, step and attempt and reject unknown artifacts" do
    {target, other_attempt} = fixture()
    {other_target, _} = fixture()
    context = DashboardHost.Demo.context()
    foreign_context = %{context | scope: %{context.scope | tenant: "other"}}

    assert {:error, :unavailable} =
             DashboardHost.Artifacts.fetch(
               %{instance: DashboardHost.Loom, context: foreign_context},
               target
             )

    for forged <- [
          %{target | step_id: "review"},
          %{target | attempt_id: other_attempt},
          %{target | workflow_id: other_target.workflow_id},
          %{target | attempt_id: "missing"}
        ] do
      assert get(build_conn(), DashboardHost.Artifacts.path(forged)) |> response(404) ==
               "Artifact unavailable"
    end

    assert get(
             build_conn(),
             String.replace(DashboardHost.Artifacts.path(target), "report.json", "secret.json")
           )
           |> response(404) == "Artifact unavailable"

    denied = build_conn() |> init_test_session(%{"demo_user" => "intruder"})

    assert get(denied, DashboardHost.Artifacts.path(target) <> "?actor=admin&tenant=other")
           |> response(404) == "Artifact unavailable"
  end

  test "saved links recheck artifact and native read permission after revocation" do
    {target, _} = fixture()
    report_path = DashboardHost.Artifacts.path(target) <> "?workspace=studio"
    {:ok, view, _} = live(build_conn(), "/loom/runs/#{target.workflow_id}?step=draft")

    for flag <- [:allow_artifacts, :allow_reads] do
      Application.put_env(:dashboard_host, flag, false)
      on_exit(fn -> Application.delete_env(:dashboard_host, flag) end)
      conn = get(build_conn(), report_path)
      assert response(conn, 404) == "Artifact unavailable"
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
      send(view.pid, :refresh)
      refute has_element?(view, "#attempt-artifacts a")
      Application.delete_env(:dashboard_host, flag)
      send(view.pid, :refresh)
      assert has_element?(view, "#attempt-artifacts a")
    end
  end
end
