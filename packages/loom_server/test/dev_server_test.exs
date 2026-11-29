defmodule Loom.Server.DevServerTest do
  # The development server: workflow JSON files in, in-memory runs, dev tokens and
  # a virtual clock that HTTP can advance.
  use ExUnit.Case, async: false
  alias Loom.Client.Worker, as: W

  @day 86_400_000

  setup do
    dir = Path.join(System.tmp_dir!(), "loom-dev-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    on_exit(fn -> :loom_clock.virtual(false) end)

    step = fn id, deps ->
      %{
        "id" => id,
        "kind" => "operation",
        "dependencies" => deps,
        "operation" => "agent.#{id}",
        "operation_version" => "1",
        "input" => %{}
      }
    end

    workflow = %{
      "schema_version" => 1,
      "name" => "nightly",
      "definition_version" => "1",
      "policy_version" => "1",
      "limits" => %{
        "max_steps" => 4,
        "max_attempts" => 2,
        "max_duration_ms" => 3 * @day,
        "max_output_bytes" => 4096,
        "max_cost_microunits" => 0
      },
      "steps" => [
        step.("plan", []),
        %{"id" => "wait", "kind" => "sleep", "dependencies" => ["plan"], "duration_ms" => @day},
        step.("report", ["wait"])
      ]
    }

    File.write!(Path.join(dir, "nightly.json"), Jason.encode!(workflow))
    File.write!(Path.join(dir, "operations.json"), ~s({"agent.plan@1": {"effect": "billable"}}))

    [_instance, server] =
      for child <- Loom.Server.Dev.children(workflows: dir, port: 0, name: __MODULE__.Instance),
          do: start_supervised!(child)

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    url = "http://127.0.0.1:#{port}"
    %{app: %{url: url, token: "dev"}, worker: %{url: url, token: "dev-worker"}}
  end

  defp work(worker, operation) do
    filters = %{
      "operations" => [%{"operation" => operation, "version" => "1"}],
      "wait_ms" => 5_000
    }

    {:ok, %{"attempts" => [attempt]}} = W.discover(worker, filters)

    id =
      Map.take(attempt, ["workflow_id", "attempt_id"]) |> Map.put("claim_id", "dev-#{operation}")

    {:ok, _} = W.claim(worker, id)
    {:ok, _} = W.start(worker, id)

    {:ok, _} =
      W.complete(
        worker,
        Map.merge(id, %{
          "outcome" => "completed",
          "output" => %{"by" => operation},
          "receipt_ref" => "r"
        })
      )
  end

  test "a run from a JSON definition sleeps a virtual day on request", c do
    {:ok, %{"workflow_id" => run}} =
      Loom.Client.submit(c.app, %{
        "command_id" => "n1",
        "host_run_id" => "n1",
        "workflow" => "nightly",
        "version" => "1",
        "input" => %{}
      })

    # Not while the run has an attempt queued.
    assert {:ok, %{"skipped" => false}} = Loom.Client.Dev.skip_time(c.app, run)
    work(c.worker, "agent.plan")

    {:ok, %{"mode" => "virtual", "timers" => timers}} = Loom.Client.Dev.time(c.app)
    assert timers >= 1

    eventually = fn check ->
      Enum.find_value(1..100, fn _ -> check.() || (Process.sleep(20) && nil) end)
    end

    assert eventually.(fn ->
             {:ok, r} = Loom.Client.get(c.app, run)
             Enum.find(r["steps"], &(&1["id"] == "wait"))["status"] == "sleeping"
           end)

    # Sleeping on time alone: one skip ends the virtual day.
    {:ok, %{"now_unix_ms" => before}} = Loom.Client.Dev.time(c.app)

    assert {:ok, %{"skipped" => true, "now_unix_ms" => now}} =
             Loom.Client.Dev.skip_time(c.app, run)

    assert now - before >= @day - 1_000
    assert {:ok, %{"skipped" => false}} = Loom.Client.Dev.skip_time(c.app, "wf-unknown")
    work(c.worker, "agent.report")

    assert eventually.(fn ->
             {:ok, r} = Loom.Client.get(c.app, run)
             r["status"] == "completed"
           end)

    {:ok, %{"skipped" => _}} = Loom.Client.Dev.skip_time(c.app)
    assert {:error, %{status: 422}} = Loom.Client.Dev.advance_time(c.app, -1)

    # Each token keeps to its role.
    assert {:error, %{status: 403}} = W.discover(c.app, %{"operations" => []})

    assert {:error, %{status: 403}} =
             Loom.Client.submit(c.worker, %{
               "command_id" => "n2",
               "host_run_id" => "n2",
               "workflow" => "nightly",
               "version" => "1",
               "input" => %{}
             })

    assert {:error, %{status: 401}} = Loom.Client.Dev.time(%{c.app | token: "other"})
  end

  test "faults injected over HTTP cut workers off for a virtual while", c do
    partition = %{"kind" => "partition", "duration_ms" => 60_000}
    assert {:ok, %{"fault_id" => _}} = Loom.Client.Dev.inject_fault(c.app, partition)
    plan = %{"operations" => [%{"operation" => "agent.plan", "version" => "1"}]}
    assert {:error, %{status: 503}} = W.discover(c.worker, plan)
    {:ok, _} = Loom.Client.Dev.advance_time(c.app, 60_000)
    assert {:ok, %{"attempts" => []}} = W.discover(c.worker, plan)

    crash = %{"kind" => "crash", "key" => "charge", "at" => "after_call", "times" => 2}
    assert {:ok, _} = Loom.Client.Dev.inject_fault(c.app, crash)

    assert {:ok, %{"faults" => [%{"kind" => "partition"}, %{"kind" => "crash", "fired" => 0}]}} =
             Loom.Client.Dev.faults(c.app)

    assert {:error, %{status: 422, response: %{"error" => %{"code" => "invalid_fault"}}}} =
             Loom.Client.Dev.inject_fault(c.app, %{"kind" => "meteor"})

    assert {:ok, %{"faults" => []}} = Loom.Client.Dev.clear_faults(c.app)
    assert {:ok, %{"faults" => []}} = Loom.Client.Dev.faults(c.app)
  end

  test "operations get their declared effect, or idempotent_mutation" do
    workflows = %{
      {"w", "1"} => %{
        steps: [
          %{kind: :operation, operation: "a", operation_version: "1"},
          %{
            kind: :loop,
            generate: %{operation: "g", operation_version: "1"},
            verify: %{operation: "v", operation_version: "1"}
          },
          %{
            kind: :child,
            definition: %{steps: [%{kind: :operation, operation: "c", operation_version: "2"}]}
          }
        ]
      }
    }

    ops = Loom.Server.Dev.operations(workflows, %{"a@1" => %{"effect" => "billable"}})
    assert Map.keys(ops) |> Enum.sort() == [{"a", "1"}, {"c", "2"}, {"g", "1"}, {"v", "1"}]
    assert ops[{"a", "1"}].effect == :billable and ops[{"g", "1"}].effect == :idempotent_mutation
    assert Enum.all?(Map.values(ops), &(&1.dispatch == :remote and &1.journaled))
  end

  test "an operation can be a built-in HTTP destination" do
    workflows = %{
      {"w", "1"} => %{steps: [%{kind: :operation, operation: "h", operation_version: "1"}]}
    }

    http = %{
      "base_url" => "https://api.example.com/v2",
      "allow" => [["POST", "/charges"], ["GET", "/charges/*"]],
      "headers" => %{"Authorization" => %{"env" => "DEV_TOKEN", "prefix" => "Bearer "}},
      "idempotency_header" => "Idempotency-Key",
      "timeout_ms" => 3000
    }

    %{{"h", "1"} => op} = Loom.Server.Dev.operations(workflows, %{"h@1" => %{"http" => http}})
    assert op.module == Loom.HTTP and op.effect == :idempotent_mutation
    refute Map.has_key?(op, :dispatch)
    assert op.options.headers == %{"authorization" => {:env, "DEV_TOKEN", "Bearer "}}
    assert op.options.base.prefix == "/v2" and op.options.timeout_ms == 3000

    assert_raise ArgumentError, fn ->
      Loom.Server.Dev.operations(workflows, %{"h@1" => %{"http" => Map.put(http, "colour", 1)}})
    end
  end
end
