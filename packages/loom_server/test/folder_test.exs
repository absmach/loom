# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.FolderTest do
  # One folder of workflow JSON and operations.json, for every server that serves it.
  use ExUnit.Case, async: true
  alias Loom.Server.Folder

  @moduletag :tmp_dir

  defp step(id, operation, extra \\ %{}),
    do:
      Map.merge(
        %{
          "id" => id,
          "kind" => "operation",
          "dependencies" => [],
          "operation" => operation,
          "operation_version" => "1",
          "input" => %{}
        },
        extra
      )

  defp definition(name, steps, extra \\ %{}),
    do:
      Map.merge(
        %{
          "schema_version" => 1,
          "name" => name,
          "definition_version" => "1",
          "policy_version" => "1",
          "limits" => %{
            "max_steps" => 4,
            "max_attempts" => 2,
            "max_duration_ms" => 60_000,
            "max_output_bytes" => 4096,
            "max_cost_microunits" => 0
          },
          "steps" => steps
        },
        extra
      )

  defp write(dir, file, value), do: File.write!(Path.join(dir, file), Jason.encode!(value))

  defp problem(dir, settings) do
    write(dir, "operations.json", settings)
    Exception.message(assert_raise(ArgumentError, fn -> Folder.load!(dir) end))
  end

  test "a failure handler's and an undo's operations are registered too", %{tmp_dir: dir} do
    undo = %{"compensate" => %{"operation" => "refund", "operation_version" => "1"}}
    handler = definition("alarm", [step("tell", "page")])

    write(
      dir,
      "w.json",
      definition("w", [step("pay", "charge", undo)], %{"on_failure" => handler})
    )

    # An undo a worker registers with a call is named by no definition.
    write(dir, "operations.json", %{"release@2" => %{}})

    assert %{workflows: workflows, instance: [{:operations, operations} | _]} = Folder.load!(dir)
    assert Map.keys(workflows) == [{"w", "1"}]

    assert Enum.sort(Map.keys(operations)) ==
             [{"charge", "1"}, {"page", "1"}, {"refund", "1"}, {"release", "2"}]
  end

  test "the whole operations.json reaches the instance", %{tmp_dir: dir} do
    write(dir, "w.json", definition("w", [step("a", "a")]))

    write(dir, "operations.json", %{
      "a@1" => %{
        "effect" => "billable",
        "lease_ms" => 120_000,
        "automatic_retry" => true,
        "recovery" => %{
          "billable" => "suspend",
          "uncertain" => "reconcile",
          "on_unresolved" => "fail"
        }
      },
      "plain@1" => %{"journaled" => false},
      "rate_limits" => %{
        "tpm" => %{"limit" => 10, "period_ms" => 60_000, "partition" => "tenant", "max_keys" => 5}
      },
      "circuit_breakers" => %{
        "model" => %{"failure_threshold" => 2, "open_ms" => 1000, "when_open" => "fail"},
        "defaults" => %{}
      },
      "lease_ms" => 5000,
      "max_outstanding" => 200,
      "restart_recovery" => "explicit"
    })

    %{instance: options} = Folder.load!(dir)

    assert %{
             effect: :billable,
             lease_ms: 120_000,
             automatic_retry: true,
             journaled: true,
             recovery: %{billable: :suspend, uncertain: :reconcile, on_unresolved: :fail}
           } = options[:operations][{"a", "1"}]

    assert options[:operations][{"plain", "1"}].journaled == false
    assert options[:remote] == %{lease_ms: 5000, max_outstanding: 200}
    assert options[:restart_recovery] == :explicit

    assert options[:rate_limits] ==
             %{"tpm" => %{limit: 10, period_ms: 60_000, partition: :tenant, max_keys: 5}}

    # The engine accepts all of it.
    start_supervised!(
      {Loom,
       [
         id: "folder-#{System.unique_integer([:positive])}",
         storage: :ets,
         authorization: %{module: Loom.Server.Dev.Policy, options: %{}}
       ] ++ options}
    )
  end

  test "a mistake in operations.json is named", %{tmp_dir: dir} do
    write(dir, "w.json", definition("w", [step("a", "a")]))
    limit = %{"limit" => 1, "period_ms" => 1000}

    for {settings, expected} <- [
          {%{"rate_limit" => %{}}, "rate_limit is not a setting"},
          {%{"a@1" => %{"efect" => "billable"}}, "a@1: efect is not a setting"},
          {%{"a@1" => %{"effect" => "free"}}, "a@1: effect must be one of read_only"},
          {%{"a@1" => %{"lease_ms" => 10}}, "a@1: lease_ms must be 3000 to 600000"},
          {%{"a@1" => %{"journaled" => "no"}}, "a@1: journaled has the wrong type"},
          {%{"a@1" => "billable"}, "a@1 must be an object"},
          {%{"a@" => %{}}, "a@ is not an operation"},
          {%{"a@1" => %{"recovery" => %{"billable" => "maybe"}}},
           "a@1: recovery.billable must be"},
          {%{"a@1" => %{"recovery" => %{}, "journaled" => false}},
           "a@1: recovery needs a journaled"},
          {%{"a@1" => %{"effect" => "uncertain_mutation", "automatic_retry" => true}},
           "a@1: automatic_retry is not possible"},
          {%{"a@1" => %{"http" => %{"allow" => []}}}, "a@1: http needs base_url and allow"},
          {%{"a@1" => %{"http" => %{}, "effect" => "billable"}}, "a@1 takes no other setting"},
          {%{"rate_limits" => %{"tpm" => %{"limit" => 1}}}, "rate_limits.tpm has a missing"},
          {%{"rate_limits" => %{"tpm" => Map.put(limit, "burst", 2)}},
           "rate_limits.tpm.burst is not a setting"},
          {%{"rate_limits" => %{"tpm" => %{limit | "limit" => 1.5}}},
           "rate_limits.tpm.limit must be a whole number"},
          {%{"rate_limits" => []}, "rate_limits must be an object"},
          {%{"circuit_breakers" => %{"m" => %{"open_ms" => 1}}},
           "circuit_breakers.m has a missing"},
          {%{"lease_ms" => "30s"}, "lease_ms must be 3000 to 600000"},
          {%{"max_outstanding" => 0}, "max_outstanding must be 1 to 1024"},
          {%{"restart_recovery" => "yes"}, "restart_recovery must be one of automatic, explicit"},
          {[], "the file must hold a JSON object"}
        ] do
      assert problem(dir, settings) =~ expected
    end

    File.write!(Path.join(dir, "operations.json"), "{")
    assert_raise ArgumentError, ~r/operations.json: the file/, fn -> Folder.load!(dir) end
  end

  test "a missing folder, no definitions, a bad one and a duplicate are refused", %{tmp_dir: dir} do
    assert_raise ArgumentError, ~r/no workflows folder/, fn -> Folder.load!(dir <> "/none") end
    assert_raise ArgumentError, ~r/no workflow definitions/, fn -> Folder.load!(dir) end
    assert %{workflows: w, instance: [{:operations, o} | _]} = Folder.load!(dir, empty: true)
    assert w == %{} and o == %{}

    write(dir, "a.json", definition("same", [step("a", "a")]))
    write(dir, "b.json", definition("same", [step("b", "b")]))

    assert_raise ArgumentError, ~r/b.json: another file already defines same version 1/, fn ->
      Folder.load!(dir)
    end

    write(dir, "b.json", %{"name" => "broken"})
    assert_raise ArgumentError, ~r/b.json is not a valid definition/, fn -> Folder.load!(dir) end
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

    ops = Folder.operations(workflows, %{"a@1" => %{"effect" => "billable"}})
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

    %{{"h", "1"} => op} = Folder.operations(workflows, %{"h@1" => %{"http" => http}})
    assert op.module == Loom.HTTP and op.effect == :idempotent_mutation
    refute Map.has_key?(op, :dispatch)
    assert op.options.headers == %{"authorization" => {:env, "DEV_TOKEN", "Bearer "}}
    assert op.options.base.prefix == "/v2" and op.options.timeout_ms == 3000

    assert_raise ArgumentError, fn ->
      Folder.operations(workflows, %{"h@1" => %{"http" => Map.put(http, "colour", 1)}})
    end
  end
end
