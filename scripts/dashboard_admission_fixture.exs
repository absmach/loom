# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Only the isolated PostgreSQL validation runner invokes this file.
"1" = System.fetch_env!("LOOM_PG_DASHBOARD_TEST")
true = String.ends_with?(System.fetch_env!("LOOM_PG_DATABASE"), "_browser")
{:ok, access} = DashboardHost.Access.resolve_target(%{"demo_user" => "operator"}, "review")
path = System.fetch_env!("LOOM_ADMISSION_FIXTURE")

if System.get_env("LOOM_ADMISSION_COLD") == "1" do
  expected = path |> File.read!() |> Jason.decode!()
  {:ok, page} = Loom.attention(access.instance, access.context)

  for {kind, item} <- expected do
    issue =
      Enum.find(
        page.issues,
        &(Atom.to_string(&1.kind) == kind and &1.workflow_id == item["workflow_id"])
      )

    true = issue.issue_id == item["issue_id"]
    true = issue.since_unix_ms == item["since_unix_ms"]
  end
else
  submit = fn title, operation, budget ->
    d = Loom.Testing.fixture()

    d =
      %{
        d
        | name: title,
          steps: [%{hd(d.steps) | operation: operation}],
          limits: %{d.limits | max_duration_ms: 3_600_000, max_cost_microunits: budget}
      }
      |> Map.put(:admission_policy, :suspend)

    {:ok, %{workflow_id: id}} =
      Loom.submit(access.instance, access.context, Loom.Workflow.submission(d, title, title, %{}))

    {:ok, _} = Loom.Testing.await_status(access.instance, access.context, id, :suspended)
    id
  end

  # Known billable reservation exceeds only this immutable workflow allowance.
  budget_id = submit.("UX-06 budget hold", "fixture.effect", 0)
  {:ok, before} = Loom.outstanding_capacity(access.instance, access.context)

  change = fn value, id ->
    {:ok, current} = Loom.outstanding_capacity(access.instance, access.context)

    Loom.set_outstanding_capacity(access.instance, access.context, %{
      schema_version: 1,
      command_id: id,
      expected_revision: current.revision,
      max_outstanding: value,
      reason: "Disposable admission validation"
    })
  end

  {:ok, _} = change.(0, "browser-admission-stop")
  capacity_id = submit.("UX-06 capacity hold", "fixture.draft", 1000)
  {:ok, _} = change.(before.max_outstanding, "browser-admission-restore")
  {:ok, page} = Loom.attention(access.instance, access.context)

  selected =
    page.issues
    |> Enum.filter(&(&1.workflow_id in [budget_id, capacity_id]))
    |> Map.new(&{&1.kind, Map.take(&1, [:workflow_id, :issue_id, :since_unix_ms])})

  2 = map_size(selected)
  File.write!(path, Jason.encode!(selected))
end

File.write!(System.fetch_env!("LOOM_ADMISSION_READY"), "verified")
