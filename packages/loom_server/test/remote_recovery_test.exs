# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.RemoteRecoveryTest do
  # Autonomous recovery over the worker protocol: an uncertain effect left open by a
  # lost remote attempt is settled by the next attempt's reconcile check, or fails
  # the step instead of suspending the run when the registration says so.
  use ExUnit.Case, async: false
  alias Loom.Client.Worker, as: W

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule NeverExecute do
    def execute(_, _), do: raise("remote dispatch invoked local executor")
  end

  @limits %{
    max_steps: 2,
    max_attempts: 3,
    max_duration_ms: 60_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    entry = fn recovery ->
      %{
        module: NeverExecute,
        options: %{},
        effect: :uncertain_mutation,
        dispatch: :remote,
        journaled: true,
        recovery: recovery
      }
    end

    start_supervised!(
      {Loom,
       id: "remote-recovery-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: Loom.ServerTestStorage.storage(),
       authorization: %{module: Policy, options: %{}},
       operations: %{
         {"fixture.send", "1"} => entry.(%{uncertain: :reconcile}),
         {"fixture.failfast", "1"} => entry.(%{uncertain: :suspend, on_unresolved: :fail}),
         {"fixture.hold", "1"} => entry.(%{on_unresolved: :suspend}),
         {"fixture.default", "1"} => entry.(%{})
       }}
    )

    workflow = fn name, op ->
      Loom.Workflow.new(name, definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("send", op, "1")
    end

    workflows = %{
      {"reconcile", "1"} => workflow.("reconcile", "fixture.send"),
      {"failfast", "1"} => workflow.("failfast", "fixture.failfast"),
      {"hold", "1"} => workflow.("hold", "fixture.hold"),
      {"default", "1"} => workflow.("default", "fixture.default")
    }

    server =
      start_supervised!(
        {Loom.Server,
         [
           instance: __MODULE__.Instance,
           workflows: workflows,
           http: [port: 0],
           authenticate: fn token ->
             {:ok,
              %{
                context: %{
                  schema_version: 1,
                  scope: %{tenant: "test", application: "app", resource: "runs"},
                  actor: %{id: token, authority_ref: token}
                },
                workflows: Map.keys(workflows),
                roles: if(token == "app", do: [:application], else: [:worker])
              }}
           end
         ]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    app = %{url: "http://127.0.0.1:#{port}", token: "app"}
    %{app: app, worker: %{app | token: "worker"}}
  end

  defp submit(c, workflow) do
    {:ok, %{"workflow_id" => id}} =
      Loom.Client.submit(c.app, %{
        "command_id" => workflow,
        "workflow" => workflow,
        "version" => "1",
        "host_run_id" => workflow,
        "input" => %{}
      })

    id
  end

  # Claim, start and begin the "send" call; returns the identity and begin state.
  defp begin_send(c, id, generation) do
    attempt =
      eventually(fn ->
        case W.pending(c.worker, %{"workflow_id" => id}) do
          {:ok, %{"attempts" => [a | _]}} -> a
          _ -> false
        end
      end)

    identity = %{
      "workflow_id" => id,
      "attempt_id" => attempt["attempt_id"],
      "claim_id" => "claim-" <> attempt["attempt_id"]
    }

    assert {:ok, %{"envelope" => %{"generation" => ^generation}}} = W.claim(c.worker, identity)
    assert {:ok, _} = W.start(c.worker, identity)

    {:ok, %{"state" => state}} =
      W.journal_begin(
        c.worker,
        Map.merge(identity, %{"key" => "send", "effect" => "uncertain_mutation"})
      )

    {identity, state}
  end

  # Claim and start the next attempt without beginning; returns its identity.
  defp begin_send_identity(c, id, generation) do
    attempt =
      eventually(fn ->
        case W.pending(c.worker, %{"workflow_id" => id}) do
          {:ok, %{"attempts" => [a | _]}} -> a
          _ -> false
        end
      end)

    identity = %{
      "workflow_id" => id,
      "attempt_id" => attempt["attempt_id"],
      "claim_id" => "claim-" <> attempt["attempt_id"]
    }

    assert {:ok, %{"envelope" => %{"generation" => ^generation}}} = W.claim(c.worker, identity)
    assert {:ok, _} = W.start(c.worker, identity)
    Process.put(:identity, identity)
    identity
  end

  defp begin(c, identity),
    do:
      W.journal_begin(
        c.worker,
        Map.merge(identity, %{"key" => "send", "effect" => "uncertain_mutation"})
      )

  # The worker crashed mid-call: its runtime reports the handler failure.
  defp crash(c, identity),
    do:
      W.complete(
        c.worker,
        Map.merge(identity, %{
          "outcome" => "uncertain",
          "output" => %{"reason" => "executor_failed"},
          "receipt_ref" => "crash"
        })
      )

  defp status(c, id, expected),
    do:
      eventually(fn ->
        {:ok, run} = Loom.Client.get(c.app, id)
        run["status"] == expected and run
      end)

  test "the next attempt gets the open effect as unknown and records the reconcile answer", c do
    id = submit(c, "reconcile")
    {first, "new"} = begin_send(c, id, 1)
    {:ok, _} = crash(c, first)

    {second, "unknown"} = begin_send(c, id, 2)

    {:ok, %{"state" => "completed"}} =
      W.journal_commit(
        c.worker,
        Map.merge(second, %{
          "key" => "send",
          "outcome" => "completed",
          "result" => %{"found" => true}
        })
      )

    {:ok, _} =
      W.complete(
        c.worker,
        Map.merge(second, %{
          "outcome" => "completed",
          "output" => %{"sent" => true},
          "receipt_ref" => "r"
        })
      )

    run = status(c, id, "completed")
    [lost, _] = Enum.sort_by(hd(run["steps"])["attempts"], & &1["number"])
    assert lost["retry"]["reason"] == "worker_lost"
  end

  test "by default the code records an unsettled effect as uncertain and gets it back", c do
    id = submit(c, "default")
    {first, "new"} = begin_send(c, id, 1)
    {:ok, _} = crash(c, first)

    {:ok, %{"state" => "unknown", "on_unresolved" => "surface", "idempotency_key" => key}} =
      begin(c, begin_send_identity(c, id, 2))

    unknown = %{"reason" => "outcome_unknown", "idempotency_key" => key}
    second = Process.get(:identity)

    assert {:ok, %{"state" => "uncertain"}} =
             W.journal_commit(
               c.worker,
               Map.merge(second, %{"key" => "send", "outcome" => "uncertain", "result" => unknown})
             )

    # The recorded uncertainty is what every later begin returns; it is never rerun.
    assert {:ok, %{"state" => "uncertain", "result" => ^unknown}} = begin(c, second)

    {:ok, _} =
      W.complete(
        c.worker,
        Map.merge(second, %{
          "outcome" => "completed",
          "output" => %{"told_user" => true},
          "receipt_ref" => "r"
        })
      )

    status(c, id, "completed")
    {:ok, %{"entries" => [entry]}} = Loom.Client.journal(c.app, id, "send")
    assert entry["status"] == "uncertain"
  end

  test "only an effect handed over as unknown can be recorded uncertain", c do
    id = submit(c, "default")
    {first, "new"} = begin_send(c, id, 1)

    assert {:error, %{status: 422}} =
             W.journal_commit(
               c.worker,
               Map.merge(first, %{"key" => "send", "outcome" => "uncertain", "result" => %{}})
             )
  end

  test "on_unresolved: :suspend keeps an unsettled effect for a person", c do
    id = submit(c, "hold")
    {first, "new"} = begin_send(c, id, 1)
    {:ok, _} = crash(c, first)
    {second, "unknown"} = begin_send(c, id, 2)

    {:ok, _} =
      W.complete(
        c.worker,
        Map.merge(second, %{
          "outcome" => "uncertain",
          "output" => %{"reason" => "unresolved_effect", "key" => "send"},
          "receipt_ref" => "r"
        })
      )

    status(c, id, "suspended")
  end

  test "on_unresolved: :fail fails the step instead of suspending the run", c do
    id = submit(c, "failfast")
    {first, "new"} = begin_send(c, id, 1)
    {:ok, _} = crash(c, first)
    run = status(c, id, "failed")
    assert hd(run["steps"])["status"] == "failed"
  end

  defp eventually(fun, tries \\ 300)
  defp eventually(_, 0), do: flunk("condition timed out")

  defp eventually(fun, tries) do
    case fun.() do
      falsy when falsy in [false, nil] ->
        Process.sleep(20)
        eventually(fun, tries - 1)

      value ->
        value
    end
  end
end
