# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.SignalHoldHttpTest do
  # A signal or waitpoint sent before its step waits is held over HTTP (wait_ms),
  # and every refusal says whether to try again.
  use ExUnit.Case, async: false

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  # Hands out a waitpoint, runs until the test lets it go, then waits.
  defmodule Approval do
    def execute(envelope, %{owner: owner} = options) do
      {:ok, token} = Loom.Journal.create_waitpoint(options, "link", "approved")

      {:ok, _} =
        Loom.Journal.step(options, "work", :read_only, fn ->
          send(owner, {:token, token, self()})

          receive do
            :go -> {:ok, %{}}
          end
        end)

      decision =
        case Loom.Journal.wait(options, "approval", "approved", 60_000) do
          {:ok, value} -> value
          :timeout -> nil
        end

      {:ok, _} =
        Loom.Journal.step(options, "after", :read_only, fn ->
          send(owner, {:waited, self()})

          receive do
            :go -> {:ok, %{}}
          end
        end)

      Loom.Operation.result(envelope, :completed, %{"decision" => decision})
    end
  end

  setup do
    scope = %{application: "app", tenant: "t", resource: "runs"}
    context = %{schema_version: 1, scope: scope, actor: %{id: "app", authority_ref: "grant"}}

    start_supervised!(
      {Loom,
       id: "signal-hold-http-#{System.unique_integer([:positive])}",
       name: __MODULE__.Instance,
       storage: Loom.ServerTestStorage.storage(),
       authorization: %{module: Policy, options: %{}},
       operations: %{
         {"approval", "1"} => %{
           module: Approval,
           options: %{owner: self()},
           effect: :read_only,
           journaled: true
         }
       }}
    )

    definition =
      Loom.Workflow.new("approval",
        definition_version: "1",
        policy_version: "1",
        limits: %{
          max_steps: 2,
          max_attempts: 2,
          max_duration_ms: 60_000,
          max_output_bytes: 4096,
          max_cost_microunits: 0
        }
      )
      |> Loom.Workflow.operation("approve", "approval", "1")

    server =
      start_supervised!(
        {Loom.Server,
         instance: __MODULE__.Instance,
         workflows: %{{"approval", "1"} => definition},
         http: [port: 0],
         authenticate: fn
           "app" ->
             {:ok, %{context: context, workflows: [{"approval", "1"}], roles: [:application]}}

           _ ->
             :error
         end}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{app: %{url: "http://127.0.0.1:#{port}", token: "app"}}
  end

  defp start(app, id) do
    {:ok, %{"workflow_id" => run}} =
      Loom.Client.submit(app, %{
        "command_id" => id,
        "host_run_id" => id,
        "workflow" => "approval",
        "version" => "1",
        "input" => %{}
      })

    assert_receive {:token, token, work}, 5_000
    {run, token, work}
  end

  defp signal(app, run, id, extra \\ %{}) do
    {:ok, %{"revision" => revision}} = Loom.Client.get(app, run)

    Loom.Client.signal(
      app,
      run,
      Map.merge(
        %{
          "command_id" => id,
          "expected_revision" => revision,
          "step_id" => "approve",
          "signal_name" => "approved",
          "value" => %{"by" => id}
        },
        extra
      )
    )
  end

  defp output(app, run) do
    Enum.find_value(1..300, fn _ ->
      {:ok, r} = Loom.Client.get(app, run)
      (r["status"] == "completed" and hd(r["steps"])["output"]) || (Process.sleep(20) && nil)
    end)
  end

  test "a signal before the step waits is refused with the run's and the step's state, or held",
       %{app: app} do
    {run, _, work} = start(app, "signal")

    assert {:error,
            %{
              status: 422,
              response: %{
                "error" => %{
                  "code" => "signal_not_waiting",
                  "run_status" => "active",
                  "step_status" => "running",
                  "revision" => revision
                }
              }
            }} = signal(app, run, "now")

    assert is_integer(revision)

    held = Task.async(fn -> signal(app, run, "held", %{"wait_ms" => 10_000}) end)
    Process.sleep(150)
    assert Task.yield(held, 0) == nil
    send(work, :go)
    assert {:ok, %{"accepted" => true}} = Task.await(held, 15_000)
    assert_receive {:waited, after_wait}, 5_000

    # The wait it named is over: no retry will change that.
    assert {:error,
            %{
              status: 409,
              response: %{"error" => %{"code" => "wait_closed", "run_status" => "active"}}
            }} = signal(app, run, "late", %{"wait_key" => "approval"})

    send(after_wait, :go)
    assert output(app, run) == %{"decision" => %{"by" => "held"}}

    assert {:error,
            %{
              status: 422,
              response: %{
                "error" => %{"code" => "workflow_not_active", "run_status" => "completed"}
              }
            }} = signal(app, run, "ended")
  end

  test "a waitpoint completed before the step waits is held until it does", %{app: app} do
    {run, token, work} = start(app, "waitpoint")

    held =
      Task.async(fn ->
        Loom.Client.complete_waitpoint(app, token, %{"approved" => true}, wait_ms: 10_000)
      end)

    Process.sleep(150)
    assert Task.yield(held, 0) == nil
    send(work, :go)
    assert {:ok, _} = Task.await(held, 15_000)
    assert_receive {:waited, after_wait}, 5_000
    send(after_wait, :go)
    assert output(app, run) == %{"decision" => %{"approved" => true}}
  end
end
