# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomRateLimitTest do
  # Shared rate limits on the virtual clock: steps wait at dispatch for their
  # buckets, journaled code acquires and settles units, and limiters are read back.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Record do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:ran, envelope.workflow_id})
      Loom.Operation.result(envelope, :completed, %{})
    end
  end

  # Journaled code: acquire before a "model call", then settle the real usage.
  defmodule Agent do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner} = options) do
      input = envelope.input["workflow"]

      {:ok, grant} =
        Loom.Journal.rate_limit(options, "tokens", "tpm",
          units: input["estimate"],
          key: input["user"],
          wait_ms: 0
        )

      {:ok, _} =
        Loom.Journal.step(options, "call", :read_only, fn ->
          send(owner, {:called, envelope.workflow_id, grant})
          {:ok, %{"used" => input["used"]}}
        end)

      {:ok, settled} =
        Loom.Journal.settle_rate_limit(options, "tokens-used", "tokens", input["used"])

      again = Loom.Journal.settle_rate_limit(options, "tokens-again", "tokens", 1)
      send(owner, {:settled, envelope.workflow_id, settled, again})
      Loom.Operation.result(envelope, :completed, %{})
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "rate"},
    actor: %{id: "user", authority_ref: "grant"}
  }
  @minute 60_000
  @limits %{
    max_steps: 2,
    max_attempts: 1,
    max_duration_ms: 86_400_000,
    max_output_bytes: 4096,
    max_cost_microunits: 0
  }

  setup do
    Loom.Clock.virtual()
    on_exit(fn -> :loom_clock.virtual(false) end)

    i =
      start_supervised!(
        {Loom,
         id: "rate-#{System.unique_integer([:positive])}",
         storage: :ets,
         authorization: %{module: Policy, options: %{}},
         rate_limits: %{
           "api" => %{limit: 2, period_ms: @minute},
           "tpm" => %{limit: 100, period_ms: @minute, partition: :tenant}
         },
         operations: %{
           {"fixture.record", "1"} => %{
             module: Record,
             options: %{owner: self()},
             effect: :read_only
           },
           {"agent.call", "1"} => %{
             module: Agent,
             options: %{owner: self()},
             effect: :read_only,
             journaled: true
           }
         }}
      )

    %{i: i}
  end

  defp definition(rate_limits) do
    Loom.Workflow.new("limited", definition_version: "1", policy_version: "1", limits: @limits)
    |> Loom.Workflow.operation("call", "fixture.record", "1", rate_limits: rate_limits)
  end

  defp submit(i, definition, id, input \\ %{}) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, input))

    run
  end

  defp step(i, run) do
    {:ok, snapshot} = Loom.get(i, @context, run)
    hd(snapshot.steps)
  end

  defp limiter(i, name) do
    {:ok, %{limiters: limiters}} = Loom.rate_limits(i, @context)
    Enum.find(limiters, &(&1.name == name))
  end

  test "steps wait at dispatch until their bucket refills", %{i: i} do
    d = definition([%{limiter: "api"}])
    [a, b, c] = for id <- ~w(a b c), do: submit(i, d, id)

    assert_receive {:ran, first}, 2_000
    assert_receive {:ran, second}, 2_000
    refute_receive {:ran, _}, 300

    [waiting] = [a, b, c] -- [first, second]
    limited = step(i, waiting)
    assert limited.status == :ready
    assert limited.rate_limited.limiters == ["api"]
    assert %{buckets: [%{key: :null, available: 0}]} = limiter(i, "api")

    # Two per minute refill one unit every 30 seconds.
    {:ok, _} = Loom.Clock.advance(29_000)
    refute_receive {:ran, _}, 300
    {:ok, _} = Loom.Clock.advance(1_000)
    assert_receive {:ran, ^waiting}, 2_000
    {:ok, _} = Loom.Testing.await_status(i, @context, waiting, :completed)
    refute Map.has_key?(step(i, waiting), :rate_limited)
  end

  test "automatic time skipping passes a rate-limit wait", %{i: i} do
    start_supervised!(Loom.Clock.auto_skip(i))
    d = definition([%{limiter: "api"}])
    runs = for id <- ~w(s1 s2 s3), do: submit(i, d, id)
    for run <- runs, do: assert_receive({:ran, ^run}, 3_000)
  end

  test "each key has its own bucket", %{i: i} do
    d = definition([%{limiter: "api", key: ["user"], units: 2}])
    u1 = submit(i, d, "k1", %{"user" => "u1"})
    u2 = submit(i, d, "k2", %{"user" => "u2"})
    assert_receive {:ran, ^u1}, 2_000
    assert_receive {:ran, ^u2}, 2_000

    again = submit(i, d, "k3", %{"user" => "u1"})
    refute_receive {:ran, _}, 300
    assert step(i, again).rate_limited.limiters == ["api"]
    assert limiter(i, "api").active_keys == 2

    {:ok, _} = Loom.Clock.advance(@minute)
    assert_receive {:ran, ^again}, 2_000
  end

  test "journaled code acquires, yields while short and settles real usage", %{i: i} do
    d =
      Loom.Workflow.new("agent", definition_version: "1", policy_version: "1", limits: @limits)
      |> Loom.Workflow.operation("think", "agent.call", "1")

    first = submit(i, d, "j1", %{"estimate" => 60, "used" => 80, "user" => "u"})
    assert_receive {:called, ^first, %{"units" => 60, "remaining" => 40}}, 2_000
    assert_receive {:settled, ^first, %{"delta" => 20}, again}, 2_000
    assert {:error, %{code: :rate_limit_already_settled}} = again
    {:ok, _} = Loom.Testing.await_status(i, @context, first, :completed)

    # 20 left: the next 60-unit estimate yields until 40 more refill (24 s).
    second = submit(i, d, "j2", %{"estimate" => 60, "used" => 10, "user" => "u"})
    refute_receive {:called, _, _}, 300
    paused = step(i, second)
    assert paused.status == :sleeping
    assert paused.yield.kind == :rate_limit

    {:ok, _} = Loom.Clock.advance(24_000)
    assert_receive {:called, ^second, %{"units" => 60, "remaining" => 0}}, 2_000
    assert_receive {:settled, ^second, %{"delta" => -50}, _}, 2_000
    {:ok, _} = Loom.Testing.await_status(i, @context, second, :completed)

    # The refund is back in the tenant's bucket.
    assert %{partition: :tenant, buckets: [%{key: "u", available: 50}]} = limiter(i, "tpm")

    {:ok, %{entries: entries}} = Loom.journal(i, @context, second, "think")
    tokens = Enum.find(entries, &(&1.key == "tokens"))
    assert tokens.granted and tokens.units == 60 and tokens.settled_units == 10
  end

  defp change(i, id, revision, limiter, fields) do
    Loom.set_rate_limit(
      i,
      @context,
      Map.merge(
        %{command_id: id, expected_revision: revision, limiter: limiter, reason: "tier change"},
        fields
      )
    )
  end

  test "operators change, add and remove limiters at runtime", %{i: i} do
    assert {:ok, %{revision: 0}} = Loom.rate_limits(i, @context)

    lower = %{limit: 1, period_ms: @minute}
    assert {:ok, receipt} = change(i, "c1", 0, "api", lower)
    assert %{revision: 1, previous: %{limit: 2}, current: %{limit: 1}, limiter: "api"} = receipt
    assert {:ok, ^receipt} = change(i, "c1", 0, "api", lower)
    assert {:ok, ^receipt} = Loom.rate_limit_result(i, @context, "c1")

    assert {:error, %{code: :idempotency_conflict}} =
             change(i, "c1", 0, "api", %{lower | limit: 3})

    assert {:error, %{code: :stale_revision}} = change(i, "c2", 0, "api", lower)

    # One per minute now: the second run waits.
    d = definition([%{limiter: "api"}])
    first = submit(i, d, "r1")
    assert_receive {:ran, ^first}, 2_000
    second = submit(i, d, "r2")
    refute_receive {:ran, _}, 300

    # Raising it keeps the empty bucket empty, but it refills four times faster.
    assert {:ok, %{revision: 2}} = change(i, "c2", 1, "api", %{limit: 4, period_ms: @minute})
    {:ok, _} = Loom.Clock.advance(15_000)
    assert_receive {:ran, ^second}, 2_000

    assert {:ok, %{revision: 3}} =
             change(i, "c3", 2, "new", %{limit: 5, period_ms: 10_000, partition: :tenant})

    assert {:ok, %{revision: 4, current: :null}} = change(i, "c4", 3, "tpm", %{remove: true})

    assert {:error, %{code: :rate_limiter_not_configured}} =
             change(i, "c5", 4, "tpm", %{remove: true})

    assert {:error, %{code: :invalid_rate_limiter}} = change(i, "c5", 4, "bad", %{limit: 5})

    assert {:ok, %{revision: 4, limiters: limiters}} = Loom.rate_limits(i, @context)
    assert Enum.map(limiters, & &1.name) == ["api", "new"]

    assert {:error, %{reason: {:unknown_rate_limiter, "tpm"}}} =
             Loom.submit(
               i,
               @context,
               Loom.Workflow.submission(definition([%{limiter: "tpm"}]), "t", "t", %{})
             )

    assert {:ok, _} =
             Loom.submit(
               i,
               @context,
               Loom.Workflow.submission(definition([%{limiter: "new"}]), "n", "n", %{})
             )
  end

  test "submission rejects unknown limiters and oversized units", %{i: i} do
    for {limits, reason} <- [
          {[%{limiter: "missing"}], {:unknown_rate_limiter, "missing"}},
          {[%{limiter: "api", units: 3}], :units_exceed_limit}
        ] do
      assert {:error, %{code: :invalid_input, reason: ^reason}} =
               Loom.submit(
                 i,
                 @context,
                 Loom.Workflow.submission(definition(limits), "x", "x", %{})
               )
    end
  end

  test "rate limiter configuration is validated with the instance" do
    for bad <- [
          %{"a" => %{limit: 0, period_ms: @minute}},
          %{"a" => %{limit: 1, period_ms: 10}},
          %{"a" => %{limit: 1, period_ms: @minute, partition: :user}},
          %{"" => %{limit: 1, period_ms: @minute}},
          %{"a" => %{limit: 1}},
          %{"a" => %{limit: 1_000_000_000, period_ms: 86_400_000}}
        ] do
      assert {:error, _} =
               Loom.start_link(
                 id: "bad-#{System.unique_integer([:positive])}",
                 storage: :ets,
                 authorization: %{module: Policy, options: %{}},
                 operations: %{},
                 rate_limits: bad
               )
    end
  end
end
