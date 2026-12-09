# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.ArtifactTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Plug.Conn, only: [get_resp_header: 2]
  @endpoint DashboardHost.Endpoint

  defmodule LargeOperation do
    @behaviour Loom.Operation
    def execute(envelope, _),
      do: Loom.Operation.result(envelope, :completed, %{"body" => String.duplicate("x", 17_000)})
  end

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
    bytes = response(conn, 200)
    digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    assert get_resp_header(conn, "x-content-sha256") == [digest]

    assert has_element?(
             view,
             "#attempt-artifacts .loom-artifact-metadata",
             "#{byte_size(bytes)} bytes"
           )

    assert has_element?(view, "#attempt-artifacts .loom-artifact-metadata", digest)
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

  test "omitted inline output produces an explicit non-downloadable artifact" do
    instance =
      start_supervised!(
        {Loom,
         id: "artifact-omitted-#{System.unique_integer([:positive])}",
         storage: :ets,
         authorization: %{module: DashboardHost.Policy, options: %{}},
         operations: %{
           {"fixture.draft", "1"} => %{
             module: LargeOperation,
             options: %{},
             effect: :read_only,
             reserve_microunits: 0
           }
         }}
      )

    definition =
      Loom.Testing.fixture()
      |> update_in([:steps], &Enum.take(&1, 1))
      |> put_in([:limits, :max_output_bytes], 32768)

    context = DashboardHost.Demo.context()
    command = Loom.Workflow.submission(definition, "omitted", "omitted", %{})
    {:ok, %{workflow_id: id}} = Loom.submit(instance, context, command)
    {:ok, %{steps: [step]}} = Loom.Testing.await_status(instance, context, id, :completed)
    target = %{workflow_id: id, step_id: step.id, attempt_id: hd(step.attempts).attempt_id}
    access = %{instance: instance, context: context, workspace: "studio"}
    assert {:error, :omitted} = DashboardHost.Artifacts.download(access, target)
    assert {:ok, [%{status: :omitted} = entry]} = DashboardHost.Artifacts.catalog(access, target)
    refute Map.has_key?(entry, :path)
    Application.put_env(:dashboard_host, :allow_artifacts, false)
    on_exit(fn -> Application.delete_env(:dashboard_host, :allow_artifacts) end)
    assert {:error, :unavailable} = DashboardHost.Artifacts.catalog(access, target)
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

  test "host expiry removes links and metadata; saved downloads and revoked catalogs fail closed" do
    {target, _} = fixture()
    path = DashboardHost.Artifacts.path(target)
    {:ok, view, _} = live(build_conn(), "/loom/runs/#{target.workflow_id}?step=draft")
    assert has_element?(view, "#attempt-artifacts a")

    Application.put_env(:dashboard_host, :artifact_expirations, %{
      target.attempt_id => System.system_time(:millisecond) - 1
    })

    on_exit(fn ->
      Application.delete_env(:dashboard_host, :artifact_expirations)
      Application.delete_env(:dashboard_host, :allow_reads)
    end)

    send(view.pid, :refresh)
    assert has_element?(view, "#attempt-artifacts", "Expired")
    refute has_element?(view, "#attempt-artifacts a")
    refute has_element?(view, "#attempt-artifacts .loom-artifact-metadata")
    conn = get(build_conn(), path)
    assert response(conn, 404) == "Artifact unavailable"
    assert get_resp_header(conn, "x-content-sha256") == []
    Application.put_env(:dashboard_host, :allow_reads, false)
    send(view.pid, :refresh)
    refute has_element?(view, "#attempt-artifacts", "Expired")
    Application.delete_env(:dashboard_host, :allow_reads)
    # Restoring native data does not remove the independent host expiry policy.
    GenServer.stop(view.pid, :normal)
    {:ok, restored, _} = live(build_conn(), "/loom/runs/#{target.workflow_id}?step=draft")
    assert has_element?(restored, "#attempt-artifacts", "Expired")
    assert get(build_conn(), path) |> response(404) == "Artifact unavailable"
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
      assert get_resp_header(conn, "x-content-sha256") == []
      send(view.pid, :refresh)
      refute has_element?(view, "#attempt-artifacts a")
      refute has_element?(view, "#attempt-artifacts .loom-artifact-metadata")
      Application.delete_env(:dashboard_host, flag)
      send(view.pid, :refresh)
      assert has_element?(view, "#attempt-artifacts a")
    end
  end

  test "accounting documents bind exact attempts, exclude private receipts and recheck permission" do
    {target, _} = fixture()
    path = DashboardHost.Artifacts.path(target, "accounting.json") <> "?workspace=studio"

    {:ok, view, _} =
      live(
        build_conn(),
        "/loom/runs/#{target.workflow_id}?tab=usage&step=draft&attempt=#{target.attempt_id}"
      )

    assert has_element?(view, "#usage-settlements a[href='#{path}']", "redacted JSON")
    conn = get(build_conn(), path)
    report = conn |> response(200) |> Jason.decode!()
    assert report["kind"] == "redacted_accounting_record"
    assert report["attempt_id"] == target.attempt_id
    assert Map.has_key?(report, "usage_history")
    refute response(conn, 200) =~ "receipt_ref"
    refute response(conn, 200) =~ "authority_ref"
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]

    assert get(build_conn(), String.replace(path, "workspace=studio", "workspace=review"))
           |> response(404)

    for flag <- [:allow_artifacts, :allow_reads] do
      Application.put_env(:dashboard_host, flag, false)

      try do
        assert get(build_conn(), path) |> response(404)
        send(view.pid, :refresh)
        refute render(view) =~ "href=\"#{path}\""
      after
        Application.delete_env(:dashboard_host, flag)
      end
    end
  end
end
