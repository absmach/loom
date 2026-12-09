# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Run through the host recovery runners with disposable storage.
# Four VMs prove effect, budget and explicit continuation recovery across abrupt exits.
[mode, evidence_path] = System.argv()
Application.put_env(:dashboard_host, :seed, false)
Application.put_env(:dashboard_host, :capacity, %{max_outstanding: 3})
Application.put_env(:dashboard_host, :budget_microunits, 60)
{:ok, _} = Application.ensure_all_started(:dashboard_host)

if Application.fetch_env!(:dashboard_host, :storage) == :postgres,
  do: false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))

context = DashboardHost.Demo.context()

await = fn await, fun, remaining ->
  if remaining == 0, do: raise("recovery qualification timed out")

  case fun.() do
    {:ok, value} ->
      value

    _ ->
      Process.sleep(20)
      await.(await, fun, remaining - 1)
  end
end

case mode do
  "commit" ->
    runs =
      for profile <- ["uncertain", "remote", "remote_lost"] do
        {:ok, %{workflow_id: id}} =
          DashboardHost.Demo.submit("Durable recovery #{profile}", profile)

        {:ok, snapshot} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :suspended)
        [attempt] = hd(snapshot.steps).attempts
        :held = attempt.capacity.status
        :reserved = attempt.budget.status
        if profile != "uncertain", do: Process.sleep(400)
        %{workflow_id: id, attempt_id: attempt.attempt_id, profile: profile}
      end

    File.write!(evidence_path, Jason.encode!(runs))
    # Skip supervisor/application shutdown after host receipts commit.
    :erlang.halt(0, flush: false)

  "verify" ->
    runs = evidence_path |> File.read!() |> Jason.decode!()

    {:ok, %{workflow_id: denied}} =
      DashboardHost.Demo.submit("Capacity after abrupt exit", "success")

    {:ok, blocked} = Loom.Testing.await_status(DashboardHost.Loom, context, denied, :failed)
    :denied = hd(hd(blocked.steps).attempts).capacity.status

    for %{"workflow_id" => id, "attempt_id" => attempt_id, "profile" => profile} <- runs do
      {:ok, snapshot} = Loom.get(DashboardHost.Loom, context, id)
      :suspended = snapshot.status
      :uncertain = hd(snapshot.steps).status
      :held = hd(hd(snapshot.steps).attempts).capacity.status
      submission = hd(hd(snapshot.steps).attempts).submission

      case profile do
        "remote" ->
          :acknowledged = submission.status
          true = submission.handle_available

        "remote_lost" ->
          :unconfirmed = submission.status
          false = submission.handle_available

        _ ->
          :ok
      end

      command = Loom.Workflow.reconciliation(snapshot, "draft", attempt_id, "after-host-crash")
      {:ok, receipt} = Loom.reconcile(DashboardHost.Loom, context, command)

      evidence =
        await.(
          await,
          fn ->
            case Loom.attempt(DashboardHost.Loom, context, id, "draft", attempt_id) do
              {:ok, %{status: :completed} = evidence} -> {:ok, evidence}
              _ -> :waiting
            end
          end,
          500
        )

      expected = if profile == "uncertain", do: "Recovered draft", else: "Remote draft"
      ^expected = evidence.output["draft"]
      :released = evidence.capacity.status
      :settled = evidence.budget.status
      7 = evidence.budget.usage_microunits
      if profile == "remote_lost", do: :recovered = evidence.submission.status
      {:ok, ^receipt} = Loom.reconcile(DashboardHost.Loom, context, command)
      {:ok, after_check} = Loom.get(DashboardHost.Loom, context, id)
      :suspended = after_check.status
      1 = hd(after_check.steps).attempt_count
      IO.puts("Recovered #{profile} after abrupt VM exit; no workflow replay")

      if profile == "uncertain" do
        # One local slot is free, but 7 used + 40 reserved + 20 requested exceeds 60.
        {:ok, %{workflow_id: over}} = DashboardHost.Demo.submit("Budget still reserved", "remote")
        {:ok, failed} = Loom.Testing.await_status(DashboardHost.Loom, context, over, :failed)
        :instance_budget_exhausted = hd(hd(failed.steps).attempts).budget.reason
      end
    end

    {:ok, %{workflow_id: admitted}} =
      DashboardHost.Demo.submit("Capacity after recovery", "success")

    {:ok, _} =
      Loom.Testing.await_status(DashboardHost.Loom, context, admitted, :waiting_for_approval)

    IO.puts("Outstanding capacity survives abrupt exit and is released by verified recovery")
    {:ok, %{workflow_id: held}} = DashboardHost.Demo.submit("New budget reservation", "remote")
    {:ok, snapshot} = Loom.Testing.await_status(DashboardHost.Loom, context, held, :suspended)
    :reserved = hd(hd(snapshot.steps).attempts).budget.status
    :erlang.halt(0, flush: false)

  "verify_budget" ->
    for %{"workflow_id" => id, "attempt_id" => attempt_id} <-
          evidence_path |> File.read!() |> Jason.decode!() do
      {:ok, evidence} = Loom.attempt(DashboardHost.Loom, context, id, "draft", attempt_id)
      :settled = evidence.budget.status
      7 = evidence.budget.usage_microunits
    end

    # Persisted charges 21 + unresolved reservation 20 leave only 19 available.
    {:ok, %{workflow_id: denied}} = DashboardHost.Demo.submit("No restored budget", "remote")
    {:ok, failed} = Loom.Testing.await_status(DashboardHost.Loom, context, denied, :failed)
    :instance_budget_exhausted = hd(hd(failed.steps).attempts).budget.reason
    IO.puts("Verified charges and unknown reservations survive a second abrupt VM exit")
    [%{"workflow_id" => id} | _] = evidence_path |> File.read!() |> Jason.decode!()
    {:ok, before_resume} = Loom.get(DashboardHost.Loom, context, id)
    true = before_resume.continuation.eligible
    command = Loom.Workflow.resumption(before_resume, "resume-after-crash")
    {:ok, _} = Loom.resume(DashboardHost.Loom, context, command)

    {:ok, resumed} =
      Loom.Testing.await_status(DashboardHost.Loom, context, id, :waiting_for_approval)

    true = hd(resumed.steps) == hd(before_resume.steps)
    1 = Enum.at(resumed.steps, 1).attempt_count
    true = resumed.continuation.deadline_unix_ms == before_resume.continuation.deadline_unix_ms
    File.write!(evidence_path <> ".resume", :erlang.term_to_binary(command))
    :erlang.halt(0, flush: false)

  "verify_resume" ->
    command =
      evidence_path |> Kernel.<>(".resume") |> File.read!() |> :erlang.binary_to_term([:safe])

    id = command.workflow_id
    # Instance startup schedules recovery asynchronously; wait for its persisted result.
    {:ok, snapshot} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :suspended)
    :suspended = snapshot.status
    :interrupted = snapshot.continuation.status
    1 = snapshot.continuation.count
    1 = hd(snapshot.steps).attempt_count
    1 = Enum.at(snapshot.steps, 1).attempt_count
    7 = hd(hd(snapshot.steps).attempts).budget.usage_microunits
    {:ok, %{accepted: true}} = Loom.resume(DashboardHost.Loom, context, command)
    {:ok, still_paused} = Loom.get(DashboardHost.Loom, context, id)
    :suspended = still_paused.status
    # Recovery may still settle its final revision after publishing suspended.
    # Re-read only after a stale-revision refusal; never retry another error or
    # weaken the revision checks on an accepted command.
    await.(
      await,
      fn ->
        {:ok, current} = Loom.get(DashboardHost.Loom, context, id)
        :suspended = current.status
        1 = current.continuation.count
        fresh = Loom.Workflow.resumption(current, "explicit-resume-again")

        case Loom.resume(DashboardHost.Loom, context, fresh) do
          {:error, %{code: :stale_revision}} -> :waiting
          {:ok, _} = accepted -> accepted
          error -> raise "unexpected continuation refusal: #{inspect(error)}"
        end
      end,
      50
    )

    {:ok, resumed} =
      Loom.Testing.await_status(DashboardHost.Loom, context, id, :waiting_for_approval)

    2 = resumed.continuation.count
    1 = hd(resumed.steps).attempt_count
    1 = Enum.at(resumed.steps, 1).attempt_count
    true = resumed.continuation.deadline_unix_ms == snapshot.continuation.deadline_unix_ms

    IO.puts(
      "Explicit continuation survives abrupt exit; receipt replay admits no work and fresh continuation preserves outputs and charges"
    )
end
