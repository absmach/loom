# Run through scripts/check_host_effect_recovery.py in a disposable Mnesia directory.
# Two distinct VMs prove a lost host response can be inspected after abrupt exit.
[mode, evidence_path] = System.argv()
Application.put_env(:dashboard_host, :seed, false)
Application.put_env(:dashboard_host, :capacity, %{max_outstanding: 3})
{:ok, _} = Application.ensure_all_started(:dashboard_host)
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
      if profile == "remote_lost", do: :recovered = evidence.submission.status
      {:ok, ^receipt} = Loom.reconcile(DashboardHost.Loom, context, command)
      {:ok, after_check} = Loom.get(DashboardHost.Loom, context, id)
      :suspended = after_check.status
      1 = hd(after_check.steps).attempt_count
      IO.puts("Recovered #{profile} after abrupt VM exit; no workflow replay")
    end

    {:ok, %{workflow_id: admitted}} =
      DashboardHost.Demo.submit("Capacity after recovery", "success")

    {:ok, _} =
      Loom.Testing.await_status(DashboardHost.Loom, context, admitted, :waiting_for_approval)

    IO.puts("Outstanding capacity survives abrupt exit and is released by verified recovery")
end
