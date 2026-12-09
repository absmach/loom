# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomJournalStoppedTest do
  # A run that stops commits its new status, cancels its child runs and then ends
  # its steps' code. A journal call made in between is refused, and the attempt
  # ends there: code that ignored the refusal would go on as if it had slept or
  # spawned, and complete the step, whose result a rewind then reuses.
  use ExUnit.Case, async: false
  @moduletag :capture_log

  defmodule Policy do
    @behaviour Loom.Authorization

    # Holds the submission of a child named by the test until it says go.
    def authorize(:child_start, _, _, _) do
      case :persistent_term.get(:loom_stopped_hold, nil) do
        nil ->
          :allow

        {owner, decision} ->
          send(owner, {:submitting, self()})
          receive do: (:submit -> decision)
      end
    end

    def authorize(_, _, _, _), do: :allow
  end

  # Starts a child, waits for the test, then makes a journal call without
  # looking at what it returns.
  defmodule Careless do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      {:ok, %{workflow_id: child}} = Loom.Journal.spawn(options, "kid", "kid", %{})
      send(owner, {:ready, self(), child})
      receive do: (:go -> :ok)

      case envelope.input["step"]["call"] do
        "sleep" -> Loom.Journal.sleep(options, "next", 60_000)
        "sleep_until" -> Loom.Journal.sleep_until(options, "next", envelope.input["step"]["at"])
        "spawn" -> Loom.Journal.spawn(options, "next", "kid", %{})
        "caught" -> catch_all(fn -> Loom.Journal.sleep(options, "next", 60_000) end)
        "step" -> Loom.Journal.step(options, "next", :read_only, fn -> {:ok, %{}} end)
        "map" -> Loom.Journal.map(options, "next", :read_only, [1, 2], fn _ -> {:ok, %{}} end)
        "memory" -> Loom.Journal.put_memory(options, "next", "notes", "k", 1)
        "score" -> Loom.Journal.score(options, "next", "quality", 1)
      end

      send(owner, :went_on)
      Loom.Operation.result(envelope, :completed, %{"done" => true}, receipt_ref: "r")
    end

    defp catch_all(fun) do
      fun.()
    catch
      _, _ -> :ignored
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "journal-stopped"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @base [
    definition_version: "1",
    policy_version: "1",
    limits: %{
      max_steps: 8,
      max_attempts: 4,
      max_duration_ms: 600_000,
      max_output_bytes: 4096,
      max_cost_microunits: 0
    }
  ]

  setup do
    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"careless", "1"} => %{
             module: Careless,
             options: %{owner: self()},
             effect: :idempotent_mutation,
             journaled: true
           }
         }}
      )

    %{i: i}
  end

  for call <- ~w(sleep sleep_until spawn step map memory score) do
    test "a #{call} refused because the run is stopping ends the attempt", %{i: i} do
      %{run: run, code: code} = stopping(i, unquote(call), fn code -> send(code, :go) end)
      refute Process.alive?(code)
      refute_received :went_on
      refute step(i, run).status == :completed
    end
  end

  test "code that catches the end of its attempt does not complete the step", %{i: i} do
    %{run: run} = stopping(i, "caught", fn code -> send(code, :go) end)
    assert_received :went_on
    refute step(i, run).status == :completed
  end

  for decision <- [:allow, :deny] do
    test "a child whose submission the stop overtook is no result (#{decision})", %{i: i} do
      on_exit(fn -> :persistent_term.erase(:loom_stopped_hold) end)

      %{run: run} =
        stopping(
          i,
          "spawn",
          fn code ->
            :persistent_term.put(:loom_stopped_hold, {self(), unquote(decision)})
            send(code, :go)
            assert_receive {:submitting, ^code}, 5_000
          end,
          fn code -> send(code, :submit) end
        )

      refute_received :went_on
      refute step(i, run).status == :completed
      {:ok, %{entries: entries}} = Loom.journal(i, @context, run, "a")
      refute Enum.any?(entries, &(&1.key == "next" and &1.status in [:completed, :failed]))
    end
  end

  # Starts the run, then cancels it: the stop is committed and held there, its
  # child's coordinator suspended, while `during` acts on the step's code (`before`
  # acts just before the cancel). Returns once the step has settled.
  defp stopping(i, call, before \\ fn _ -> :ok end, during) do
    kid = Loom.Workflow.new("kid", @base) |> Loom.Workflow.wait("w", "never", 500_000)
    input = %{"call" => call, "at" => System.os_time(:millisecond) + 60_000}

    definition =
      Loom.Workflow.new("stopped", @base)
      |> Loom.Workflow.operation("a", "careless", "1",
        input: input,
        spawn: %{max_children: 2, definitions: [%{name: "kid", definition: kid}]}
      )

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, "s", "s", %{}))

    assert_receive {:ready, code, child}, 5_000
    before.(code)
    held = coordinator(i, child)
    :ok = :sys.suspend(held)

    cancel = Loom.Workflow.cancellation(snapshot(i, run), "c", "stop")
    cancelling = Task.async(fn -> Loom.cancel(i, @context, cancel) end)
    eventually(fn -> stored_status(i, run) == :cancelling end)
    assert Process.alive?(code)

    ended = Process.monitor(code)
    during.(code)
    assert_receive {:DOWN, ^ended, _, _, _}, 5_000
    :ok = :sys.resume(held)
    assert {:ok, _} = Task.await(cancelling, 15_000)
    eventually(fn -> step(i, run).status not in [:running, :ready] end)
    %{run: run, code: code}
  end

  defp coordinator(i, run) do
    {:loom_service, registry, _} = :loom_instance.options(i).job_sup
    manager = :loom_services.resolve({:loom_service, registry, :loom_project_sup_sup})
    {:ok, sup} = :loom_project_sup_sup.project_pid(manager, run)

    {_, pid, _, _} =
      List.keyfind(Supervisor.which_children(sup), :loom_project_coordinator, 0)

    pid
  end

  defp stored_status(i, run) do
    {:ok, p} = :loom_store.get(:loom_services.store(:loom_instance.options(i)), :projects, run)
    # project status: the third record field after the tag and ID.
    Enum.find(Tuple.to_list(p), &(&1 in [:active, :cancelling, :cancelled, :suspended]))
  end

  defp snapshot(i, run) do
    {:ok, snap} = Loom.get(i, @context, run)
    snap
  end

  defp step(i, run), do: hd(snapshot(i, run).steps)

  defp eventually(fun, tries \\ 250) do
    cond do
      fun.() ->
        :ok

      tries > 0 ->
        Process.sleep(20)
        eventually(fun, tries - 1)

      true ->
        flunk("condition not reached")
    end
  end
end
