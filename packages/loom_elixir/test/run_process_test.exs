defmodule LoomRunProcessTest do
  # Every active run has a process driving it, and one that crashes takes no
  # other run with it.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "process"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  setup do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{}}
      )

    %{i: i, manager: :loom_instance.service(i, :loom_project_sup_sup)}
  end

  defp waiting(i, id) do
    d =
      Loom.Workflow.new("waits",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 4,
          max_attempts: 4,
          max_duration_ms: 600_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.wait("w", "go", 300_000)

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, %{}))

    assert until(fn -> status(i, run) == :waiting_signal end)
    run
  end

  defp status(i, run) do
    {:ok, s} = Loom.get(i, @context, run)
    hd(s.steps).status
  end

  defp go(i, run) do
    {:ok, s} = Loom.get(i, @context, run)

    Loom.signal(i, @context, %{
      schema_version: 1,
      command_id: "go",
      workflow_id: run,
      expected_revision: s.revision,
      step_id: "w",
      signal_name: "go",
      value: :null
    })
  end

  defp until(fun, ms \\ 5_000),
    do: Enum.any?(1..div(ms, 25), fn _ -> fun.() || (Process.sleep(25) && false) end)

  defp pid(manager, run) do
    case :loom_project_sup_sup.project_pid(manager, run) do
      {:ok, pid} -> pid
      _ -> nil
    end
  end

  test "an active run without a process gets one", %{i: i, manager: manager} do
    run = waiting(i, "lost")
    :ok = :supervisor.terminate_child(manager, {:loom_project, run})

    capture_log(fn -> assert until(fn -> pid(manager, run) end, 10_000) end)
    assert until(fn -> match?({:ok, _}, go(i, run)) end)
    assert {:ok, _} = Loom.Testing.await_status(i, @context, run, :completed)
  end

  test "a run whose process keeps crashing leaves the others alone", %{i: i, manager: manager} do
    other = waiting(i, "other")
    before = pid(manager, other)
    broken = waiting(i, "broken")

    # A stored run its process cannot load.
    store = :loom_services.store(:loom_instance.options(i))
    {:ok, stored} = :loom_store.get(store, :projects, broken)
    %{workflow: w} = elem(stored, 5)

    :ok =
      :loom_store.put(
        store,
        :projects,
        put_elem(stored, 5, %{workflow: Map.delete(w, :deadline)})
      )

    log =
      capture_log(fn ->
        Process.exit(pid(manager, broken), :kill)
        Process.sleep(7_000)
      end)

    assert log =~ broken
    assert Process.alive?(i)
    assert pid(:loom_instance.service(i, :loom_project_sup_sup), other) == before

    # Repaired, it goes on.
    :ok = :loom_store.put(store, :projects, stored)
    capture_log(fn -> assert until(fn -> pid(manager, broken) end, 30_000) end)
    assert until(fn -> match?({:ok, _}, go(i, broken)) end)
    assert {:ok, _} = Loom.Testing.await_status(i, @context, broken, :completed)
    assert {:ok, _} = go(i, other)
  end
end
