# Run through scripts/check_host_effect_recovery.py in a disposable Mnesia directory.
# Two distinct VMs prove a lost host response can be inspected after abrupt exit.
[mode, evidence_path] = System.argv()
Application.put_env(:dashboard_host, :seed, false)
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
    {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit("Durable draft recovery", "uncertain")
    {:ok, snapshot} = Loom.Testing.await_status(DashboardHost.Loom, context, id, :suspended)
    [attempt] = hd(snapshot.steps).attempts
    File.write!(evidence_path, Jason.encode!(%{workflow_id: id, attempt_id: attempt.attempt_id}))
    # Skip supervisor/application shutdown. Host mutation/receipt already acknowledged.
    :erlang.halt(0, flush: false)

  "verify" ->
    %{"workflow_id" => id, "attempt_id" => attempt_id} =
      evidence_path |> File.read!() |> Jason.decode!()

    {:ok, snapshot} = Loom.get(DashboardHost.Loom, context, id)
    :suspended = snapshot.status
    :uncertain = hd(snapshot.steps).status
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

    %{"draft" => "Recovered draft", "version" => "draft-v1"} = evidence.output
    {:ok, ^receipt} = Loom.reconcile(DashboardHost.Loom, context, command)
    {:ok, after_check} = Loom.get(DashboardHost.Loom, context, id)
    :suspended = after_check.status
    1 = hd(after_check.steps).attempt_count
    IO.puts("Durable host receipt recovered after abrupt VM exit; no workflow replay")
end
