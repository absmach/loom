# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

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

        :deny_baseline ->
          if target.step_id == "draft",
            do: {:error, :forbidden},
            else: DashboardHost.Inspection.fetch(access, target)

        :revoke_baseline ->
          {:ok, report} = DashboardHost.Inspection.fetch(access, target)

          if target.step_id == "draft",
            do: Application.put_env(:dashboard_host, :allow_reads, false)

          {:ok, report}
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

  test "comparison selects an exact baseline, survives refresh and bookmarks, and stays passive",
       %{view: view, target: target, id: id} do
    {:ok, before} = Loom.get(DashboardHost.Loom, DashboardHost.Demo.context(), id)
    render_patch(view, "/loom/runs/#{id}?step=review")
    assert_patch(view)

    view
    |> element("#evaluation-comparison-form")
    |> render_change(%{"baseline" => Jason.encode!(["draft", target.attempt_id])})

    bookmark = assert_patch(view)
    assert bookmark =~ "compare_attempt=#{target.attempt_id}"
    assert has_element?(view, "#evaluation-comparison-results", "Same recorded evaluation")
    assert has_element?(view, "#evaluation-comparison-results", "Panel added")
    assert has_element?(view, "#evaluation-comparison-results", "Unknown outcome")
    refresh(view)
    assert has_element?(view, "#evaluation-comparison-results", target.attempt_id)
    {:ok, reopened, _} = live(build_conn(), bookmark)
    assert has_element?(reopened, "#evaluation-comparison-results", "Same recorded evaluation")
    {:ok, after_read} = Loom.get(DashboardHost.Loom, DashboardHost.Demo.context(), id)

    assert Map.take(before, [:revision, :status, :steps]) ==
             Map.take(after_read, [:revision, :status, :steps])

    view |> element("#evaluation-comparison-form") |> render_change(%{"baseline" => ""})
    assert_patch(view)
    refute has_element?(view, "#evaluation-comparison-results")
  end

  test "unchanged comparison form recovery does not rewrite unrelated bookmarks", %{
    view: view,
    target: target,
    id: id
  } do
    render_patch(view, "/loom/runs/#{id}?step=review&approval_after=1")
    assert_patch(view)
    view |> element("#evaluation-comparison-form") |> render_change(%{"baseline" => ""})
    refute_patched(view)
    value = Jason.encode!(["draft", target.attempt_id])
    view |> element("#evaluation-comparison-form") |> render_change(%{"baseline" => value})
    bookmark = assert_patch(view)
    assert bookmark =~ "approval_after=1"
    view |> element("#evaluation-comparison-form") |> render_change(%{"baseline" => value})
    refute_patched(view)
    assert has_element?(view, "#evaluation-comparison-results")
  end

  test "missing, cross-workflow and revoked baselines never leave stale comparison", %{
    view: view,
    target: target,
    id: id
  } do
    bookmark =
      "/loom/runs/#{id}?step=review&compare_step=draft&compare_attempt=#{target.attempt_id}"

    render_patch(view, bookmark)
    assert has_element?(view, "#evaluation-comparison-results")
    render_patch(view, bookmark <> "-missing")
    refute has_element?(view, "#evaluation-comparison-results")
    assert render(view) =~ "Comparison evidence is currently unavailable"
    {:ok, %{workflow_id: other_id}} = DashboardHost.Demo.submit("Other baseline", "wait", 0)

    {:ok, other} =
      Loom.Testing.await_status(
        DashboardHost.Loom,
        DashboardHost.Demo.context(),
        other_id,
        :waiting_for_approval
      )

    other_attempt =
      other.steps
      |> Enum.find(&(&1.id == "draft"))
      |> Map.fetch!(:attempts)
      |> hd()
      |> Map.fetch!(:attempt_id)

    render_patch(
      view,
      "/loom/runs/#{id}?step=review&compare_step=draft&compare_attempt=#{other_attempt}"
    )

    refute has_element?(view, "#evaluation-comparison-results")
    render_patch(view, bookmark)
    Application.put_env(:dashboard_host, :allow_inspection, false)
    refresh(view)
    refute has_element?(view, "#evaluation-comparison-results")
    Application.delete_env(:dashboard_host, :allow_inspection)
    refresh(view)
    assert has_element?(view, "#evaluation-comparison-results")
    :sys.replace_state(view.pid, fn s -> put_in(s.socket.assigns.resolver, OverrideHost) end)
    Application.put_env(:dashboard_host, :inspection_override, :deny_baseline)
    refresh(view)
    assert has_element?(view, "#attempt-inspection", "Recorded review")
    refute has_element?(view, "#evaluation-comparison-results")
    assert render(view) =~ "Comparison evidence is currently unavailable"
    Application.put_env(:dashboard_host, :inspection_override, :revoke_baseline)
    refresh(view)
    refute has_element?(view, "#attempt-inspection")
    refute has_element?(view, "#evaluation-comparison-results")
  end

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

    assert Enum.any?(
             provenance["environment"],
             &(&1["name"] == "Elixir" and &1["version"] == System.version())
           )

    assert has_element?(view, ".loom-evaluation-environment", "Evaluation environment")
    assert has_element?(view, ".loom-evaluation-environment", "Loom Elixir SDK")
    assert has_element?(view, ".loom-evaluation-environment", "Observed")
    assert has_element?(view, ".loom-evaluation-environment", "Synthetic image · no container")
    assert has_element?(view, ".loom-evaluation-environment", "Declared")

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
