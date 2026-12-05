defmodule LoomRemoteLapseTest do
  # A remote worker that claims an attempt and disappears before starting it
  # never had permission to execute: when its lease lapses, the claim is
  # released and the same attempt is offered to the next worker. A worker that
  # started does have that permission, so its lapsed attempt stays a lost worker.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule NeverHere do
    @behaviour Loom.Operation
    def execute(_, _), do: raise("a remote step ran in the instance")
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "remote-lapse"},
    actor: %{id: "worker", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 4,
    max_attempts: 3,
    max_duration_ms: 600_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         [
           id: Loom.PostgresTestStorage.id(),
           storage: Loom.PostgresTestStorage.storage(),
           authorization: %{module: Policy, options: %{}},
           operations: %{
             {"remote", "1"} => %{
               module: NeverHere,
               options: %{},
               effect: :idempotent_mutation,
               dispatch: :remote,
               lease_ms: 3000
             }
           }
         ]}
      )

    d =
      Loom.Workflow.new("remote", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("r", "remote", "1", input: %{})

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "lapse", "lapse", %{}))

    %{i: i, run: run}
  end

  defp offered(i, run, timeout \\ 10_000) do
    Enum.find_value(1..div(timeout, 50), fn _ ->
      case Loom.Workers.pending(i, @context, %{workflow_id: run}) do
        {:ok, %{attempts: [%{attempt_id: a}]}} -> a
        _ -> Process.sleep(50) && nil
      end
    end) || flunk("no attempt offered")
  end

  defp command(run, attempt, claim),
    do: %{workflow_id: run, attempt_id: attempt, claim_id: claim}

  test "a claim never started is released when its lease lapses", %{i: i, run: run} do
    attempt = offered(i, run)
    gone = command(run, attempt, "gone")
    assert {:ok, _} = Loom.Workers.claim(i, @context, gone)
    assert {:ok, %{attempts: []}} = Loom.Workers.pending(i, @context, %{workflow_id: run})

    # Offered again, as the same attempt, once the lease has lapsed.
    assert offered(i, run) == attempt
    {:ok, snap} = Loom.get(i, @context, run)
    assert snap.status == :running
    assert [%{status: :running}] = hd(snap.steps).attempts

    # The first worker's claim is no longer good for anything.
    assert {:error, _} = Loom.Workers.start(i, @context, gone)

    next = command(run, attempt, "next")
    assert {:ok, _} = Loom.Workers.claim(i, @context, next)
    assert {:ok, _} = Loom.Workers.start(i, @context, next)

    assert {:ok, _} =
             Loom.Workers.complete(
               i,
               @context,
               Map.merge(next, %{outcome: :completed, output: %{"ok" => true}, receipt_ref: "w"})
             )

    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert [%{attempt_id: ^attempt, status: :completed}] = hd(done.steps).attempts
  end

  test "a started attempt whose lease lapses is a lost worker", %{i: i, run: run} do
    attempt = offered(i, run)
    started = command(run, attempt, "started")
    assert {:ok, _} = Loom.Workers.claim(i, @context, started)
    assert {:ok, _} = Loom.Workers.start(i, @context, started)

    {:ok, snap} = Loom.Testing.await_status(i, @context, run, :suspended, timeout: 10_000)
    assert [%{status: :uncertain}] = hd(snap.steps).attempts
  end
end
