# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Invoked only against the disposable database owned by check_host_repair.py.
[mode, path] = System.argv()
Application.put_env(:dashboard_host, :seed, false)
Application.put_env(:dashboard_host, :budget_microunits, 100)
{:ok, _} = Application.ensure_all_started(:dashboard_host)

if Application.fetch_env!(:dashboard_host, :storage) == :postgres,
  do: false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))

context = DashboardHost.Demo.context()

await = fn await, fun, left ->
  if left == 0, do: raise("repair qualification timed out")

  case fun.() do
    {:ok, value} ->
      value

    _ ->
      Process.sleep(10)
      await.(await, fun, left - 1)
  end
end

step = fn run, id -> Enum.find(run.steps, &(&1.id == id)) end

case mode do
  "pause" ->
    {:ok, %{workflow_id: id}} = DashboardHost.Demo.submit("Durable repair limit", "repair_pause")

    paused =
      await.(
        await,
        fn ->
          {:ok, run} = Loom.get(DashboardHost.Loom, context, id)
          if step.(run, "assess-2").status == :running, do: {:ok, run}
        end,
        500
      )

    1 = step.(paused, "repair-1").repair.repairs_used
    1 = step.(paused, "repair-1").attempt_count
    0 = hd(step.(paused, "repair-1").attempts).budget.usage_microunits

    File.write!(
      path,
      :erlang.term_to_binary(%{
        id: id,
        snapshot: paused,
        key: Application.fetch_env!(:dashboard_host, :receipt_key)
      })
    )

    :erlang.halt(0, flush: false)

  next ->
    saved = path |> File.read!() |> :erlang.binary_to_term()
    # Restore this fixture's trusted receipt signer before authorizing recovery.
    Application.put_env(:dashboard_host, :receipt_key, saved.key)
    expected = if next == "resume", do: :suspended, else: :failed
    {:ok, run} = Loom.Testing.await_status(DashboardHost.Loom, context, saved.id, expected)
    true = run.deadline_unix_ms == saved.snapshot.deadline_unix_ms
    1 = step.(run, "repair-1").repair.repairs_used
    true = step.(run, "repair-1") == step.(saved.snapshot, "repair-1")

    if next == "resume" do
      :suspended = run.status
      original = hd(step.(run, "assess-2").attempts)

      # Recovery can publish suspended before its final task notifications settle.
      # A stale revision admits no command; refresh only that explicit refusal.
      await.(
        await,
        fn ->
          {:ok, current} = Loom.get(DashboardHost.Loom, context, saved.id)

          command =
            Loom.Workflow.reconciliation(
              current,
              "assess-2",
              original.attempt_id,
              "inspect-progress"
            )

          case Loom.reconcile(DashboardHost.Loom, context, command) do
            {:error, %{code: :stale_revision}} -> nil
            {:ok, _} = accepted -> accepted
            error -> raise "unexpected reconciliation refusal: #{inspect(error)}"
          end
        end,
        50
      )

      await.(
        await,
        fn ->
          {:ok, current} = Loom.get(DashboardHost.Loom, context, saved.id)
          if current.continuation.eligible, do: {:ok, current}
        end,
        500
      )

      {continuation, receipt} =
        await.(
          await,
          fn ->
            {:ok, current} = Loom.get(DashboardHost.Loom, context, saved.id)
            command = Loom.Workflow.resumption(current, "resume-repair")

            case Loom.resume(DashboardHost.Loom, context, command) do
              {:error, %{code: :stale_revision}} -> nil
              {:ok, receipt} -> {:ok, {command, receipt}}
              error -> raise "unexpected continuation refusal: #{inspect(error)}"
            end
          end,
          50
        )

      {:ok, final} = Loom.Testing.await_status(DashboardHost.Loom, context, saved.id, :failed)
      :repeated_candidate = step.(final, "repair-2").repair.reason
      0 = step.(final, "repair-2").attempt_count
      1 = step.(final, "repair-2").repair.repairs_used
      {:ok, ^receipt} = Loom.resume(DashboardHost.Loom, context, continuation)

      File.write!(
        path,
        :erlang.term_to_binary(
          Map.merge(saved, %{continuation: continuation, receipt: receipt, final: final})
        )
      )

      :erlang.halt(0, flush: false)
    else
      "verify" = next
      :failed = run.status
      true = run.steps == saved.final.steps
      {:ok, receipt} = Loom.resume(DashboardHost.Loom, context, saved.continuation)
      true = receipt == saved.receipt
      0 = step.(run, "repair-2").attempt_count

      IO.puts(
        "Repair admission, source evidence and repeated-candidate stop survived two abrupt VM exits"
      )
    end
end
