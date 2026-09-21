defmodule DashboardHost.InspectionTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint DashboardHost.Endpoint
  defmodule OverrideHost do
    defdelegate resolve(session), to: DashboardHost.Access
    defdelegate navigation(session), to: DashboardHost.Access
    defdelegate resolve_target(session, target), to: DashboardHost.Access

    def attempt_inspection(access, target) do
      case Application.fetch_env!(:dashboard_host, :inspection_override) do
        :revoke ->
          {:ok, report} = DashboardHost.Inspection.fetch(access, target)
          Application.put_env(:dashboard_host, :allow_reads, false)
          {:ok, report}

        :mismatch ->
          {:ok, report} = DashboardHost.Inspection.fetch(access, target)
          {:ok, %{report | target: %{target | attempt_id: "other-attempt"}}}

        :crash ->
          raise "secret catalog path"
      end
    end
  end

  setup do
    on_exit(fn ->
      for flag <- [:allow_inspection, :allow_reads, :inspection_override],
          do: Application.delete_env(:dashboard_host, flag)
    end)

    {:ok, %{workflow_id: id}} =
      DashboardHost.Demo.submit("Product evidence <script>example</script>", "wait", 0)

    {:ok, run} =
      Loom.Testing.await_status(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        id,
        :waiting_for_approval
      )

    draft = Enum.find(run.steps, &(&1.id == "draft"))
    {:ok, view, _} = live(build_conn(), "/loom/runs/#{id}?step=draft")

    %{
      view: view,
      id: id,
      target: %{workflow_id: id, step_id: "draft", attempt_id: hd(draft.attempts).attempt_id}
    }
  end

  defp refresh(view),
    do:
      (
        send(view.pid, :refresh)
        render(view)
      )

  test "non-coding evidence renders recorded content and unknown evaluation with bound identity",
       %{view: view, target: target, id: id} do
    assert has_element?(view, "#attempt-inspection", "Draft artifact")

    assert has_element?(
             view,
             "#attempt-inspection [data-status='passed']",
             "Draft content present"
           )

    assert has_element?(view, "#attempt-inspection [data-status='unknown']", "Editorial quality")

    assert has_element?(
             view,
             "#inspection-#{target.attempt_id}-draft-text",
             "A clear first draft"
           )

    refresh(view)
    assert has_element?(view, "#attempt-inspection")
    render_patch(view, "/loom/runs/#{id}?step=review")
    assert has_element?(view, "#attempt-inspection", "Recorded review")
    assert has_element?(view, "#attempt-inspection", "Fixture review outcome")
    render_patch(view, "/loom/runs/#{id}?step=accept")
    refute has_element?(view, "#attempt-inspection")
    render_patch(view, "/loom/runs/#{id}?step=review&attempt=#{target.attempt_id}")
    refute has_element?(view, "#attempt-inspection")
  end

  test "current product and native permissions independently clear previous panels", %{view: view} do
    Application.put_env(:dashboard_host, :allow_inspection, false)
    refresh(view)
    assert has_element?(view, "#attempt-inspection", "currently unavailable")
    refute has_element?(view, "#attempt-inspection details")
    Application.delete_env(:dashboard_host, :allow_inspection)
    refresh(view)
    assert has_element?(view, "#attempt-inspection details")
    Application.put_env(:dashboard_host, :allow_reads, false)
    refresh(view)
    refute has_element?(view, "#attempt-inspection")
  end

  test "recorded evaluator provenance follows its original attempt into review", %{
    view: view,
    target: target,
    id: id
  } do
    {:ok, draft} =
      Loom.attempt(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        id,
        "draft",
        target.attempt_id
      )

    provenance = draft.output["evaluation"]["provenance"]
    assert provenance["source_attempt_id"] == target.attempt_id

    assert provenance["subject_digest"] ==
             :crypto.hash(:sha256, draft.output["draft"]) |> Base.encode16(case: :lower)

    assert has_element?(view, ".loom-evaluation-provenance", "Demo content check")
    assert has_element?(view, ".loom-evaluation-provenance", provenance["subject_digest"])
    refresh(view)

    {:ok, after_read} =
      Loom.attempt(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        id,
        "draft",
        target.attempt_id
      )

    assert after_read.output == draft.output
    render_patch(view, "/loom/runs/#{id}?step=review")
    assert has_element?(view, ".loom-evaluation-provenance", "Demo reviewer")
    assert has_element?(view, ".loom-evaluation-provenance", target.attempt_id)
    {:ok, run} = Loom.get(DashboardHost.Loom, DashboardHost.Demo.context(), id)
    review = Enum.find(run.steps, &(&1.id == "review"))
    assert has_element?(view, ".loom-evaluation-provenance", hd(review.attempts).attempt_id)
    assert review.output["candidate"]["evaluation"]["provenance"] == provenance
  end

  test "wrong cached identities and host failures never expose stale evidence", %{view: view} do
    :sys.replace_state(view.pid, fn s -> put_in(s.socket.assigns.resolver, OverrideHost) end)

    for mode <- [:mismatch, :crash] do
      Application.put_env(:dashboard_host, :inspection_override, mode)
      html = refresh(view)
      assert has_element?(view, "#attempt-inspection", "currently unavailable")
      refute html =~ "secret catalog path"
      refute has_element?(view, "#attempt-inspection details")
    end
  end

  test "native permission is rechecked after host extraction", %{view: view} do
    Application.put_env(:dashboard_host, :inspection_override, :revoke)
    :sys.replace_state(view.pid, fn s -> put_in(s.socket.assigns.resolver, OverrideHost) end)
    refresh(view)
    refute has_element?(view, "#attempt-inspection details")
  end

  test "bookmarks reload passively and workspace switches remove product evidence", %{
    view: view,
    target: target
  } do
    {:ok, reloaded, _} =
      live(
        build_conn(),
        "/loom/runs/#{target.workflow_id}?step=draft&attempt=#{target.attempt_id}"
      )

    assert has_element?(reloaded, "#attempt-inspection", "Draft evaluation")
    view |> form("#workspace-navigation", workspace: "review") |> render_change()
    refute has_element?(view, "#attempt-inspection")

    render_patch(
      reloaded,
      "/loom/runs/#{target.workflow_id}?workspace=review&step=draft&attempt=#{target.attempt_id}"
    )

    refute has_element?(reloaded, "#attempt-inspection")
  end
end
