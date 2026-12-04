defmodule LoomScenarioFuzzTest do
  # Randomized scenarios: random workflows driven by random interleavings of
  # operator actions, signals, gate decisions and injected faults (and restarts
  # on PostgreSQL). After every action the invariants every run must keep are
  # checked; at the end every run is driven to a finish. A failure prints its
  # seed: LOOM_FUZZ_SEED=<seed> replays exactly that scenario, LOOM_FUZZ_RUNS=<n>
  # sets how many seeds run, LOOM_FUZZ_ACTIONS=<n> how many actions each takes.
  use ExUnit.Case, async: false

  @moduletag timeout: :infinity

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  # A plain embedded step. Counts each execution of each attempt, and fails
  # retryably on its first `fail` executions in a run.
  defmodule Work do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger}) do
      :ets.update_counter(ledger, {:attempt, envelope.attempt_id}, 1, {nil, 0})
      name = envelope.input["step"]["name"]
      runs = :ets.update_counter(ledger, {:step, envelope.workflow_id, name}, 1, {nil, 0})

      outcome = if runs <= (envelope.input["step"]["fail"] || 0), do: :failed, else: :completed
      :ets.insert(ledger, {{:result, envelope.attempt_id}, outcome, name})
      report(envelope, outcome, name)
    end

    # Reports what the attempt really did, from the ledger: an injected
    # :uncertain outcome hides it from Loom, not from the provider.
    def inspect(envelope, %{ledger: ledger}) do
      case :ets.lookup(ledger, {:result, envelope.attempt_id}) do
        [{_, :completed, name}] -> report(envelope, :completed, name)
        _ -> Loom.Operation.result(envelope, :safely_retryable, %{}, receipt_ref: "r")
      end
    end

    defp report(envelope, :failed, _),
      do:
        Loom.Operation.result(envelope, :failed, %{"reason" => "flaky"},
          retryable: true,
          receipt_ref: "r"
        )

    defp report(envelope, :completed, name),
      do: Loom.Operation.result(envelope, :completed, %{"done" => name}, receipt_ref: "r")
  end

  # A journaled step making `calls` charges through a provider that deduplicates
  # on the idempotency key, as a payment API does. Its output lists each charge,
  # so the result Loom recorded can be compared with what the provider holds.
  defmodule Charge do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger} = options) do
      :ets.update_counter(ledger, {:attempt, envelope.attempt_id}, 1, {nil, 0})
      calls = envelope.input["step"]["calls"] || 1

      charges =
        for n <- 1..calls do
          {:ok, charge} =
            Loom.Journal.step(options, "charge-#{n}", :idempotent_mutation, %{"n" => n}, fn
              %{idempotency_key: key} ->
                id = "ch-#{System.unique_integer([:positive])}"
                :ets.insert_new(ledger, {{:provider, key}, id})
                [{_, held}] = :ets.lookup(ledger, {:provider, key})
                {:ok, %{"key" => key, "id" => held}}
            end)

          charge
        end

      :ets.insert(ledger, {{:result, envelope.attempt_id}, charges})
      Loom.Operation.result(envelope, :completed, %{"charges" => charges}, receipt_ref: "r")
    end

    # The provider deduplicates, so a retry is safe whatever happened.
    def inspect(envelope, %{ledger: ledger}) do
      case :ets.lookup(ledger, {:result, envelope.attempt_id}) do
        [{_, charges}] ->
          Loom.Operation.result(envelope, :completed, %{"charges" => charges}, receipt_ref: "r")

        [] ->
          Loom.Operation.result(envelope, :safely_retryable, %{}, receipt_ref: "r")
      end
    end
  end

  # Records engine error reports (crashed processes) while a scenario runs.
  defmodule Crashes do
    def log(%{level: level} = event, %{config: %{table: table}})
        when level in [:error, :critical, :alert, :emergency] do
      :ets.insert(table, {System.unique_integer([:monotonic]), event})
    end

    def log(_, _), do: :ok
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "fuzz"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 16,
    max_attempts: 3,
    max_duration_ms: 600_000,
    max_output_bytes: 8192,
    max_cost_microunits: 0
  }

  @terminal [:completed, :failed, :cancelled, :rejected]

  test "random scenarios keep every invariant" do
    runs = String.to_integer(System.get_env("LOOM_FUZZ_RUNS", "3"))
    actions = String.to_integer(System.get_env("LOOM_FUZZ_ACTIONS", "40"))

    seeds =
      case System.get_env("LOOM_FUZZ_SEED") do
        nil -> for _ <- 1..runs, do: :rand.uniform(1_000_000_000)
        seed -> [String.to_integer(seed)]
      end

    for seed <- seeds do
      try do
        scenario(seed, actions)
      rescue
        error ->
          reraise ExUnit.AssertionError,
                  [
                    message:
                      "scenario seed #{seed} failed (LOOM_FUZZ_SEED=#{seed} replays it):\n" <>
                        Exception.format(:error, error, __STACKTRACE__)
                  ],
                  __STACKTRACE__
      end
    end
  end

  defp scenario(seed, actions) do
    :rand.seed(:exsss, {seed, seed * 7 + 1, seed * 13 + 3})
    ledger = :ets.new(:ledger, [:public, :set])
    crashes = :ets.new(:crashes, [:public, :ordered_set])
    handler = :"fuzz_crashes_#{seed}"
    :ok = :logger.add_handler(handler, Crashes, %{config: %{table: crashes}})

    options = %{ledger: ledger}

    spec = [
      id: Loom.PostgresTestStorage.id(),
      storage: Loom.PostgresTestStorage.storage(),
      authorization: %{module: Policy, options: %{}},
      fault_injection: true,
      operations: %{
        {"work", "1"} => %{module: Work, options: options, effect: :idempotent_mutation},
        {"charge", "1"} => %{
          module: Charge,
          options: options,
          effect: :idempotent_mutation,
          journaled: true
        }
      }
    ]

    state = %{
      seed: seed,
      spec: spec,
      i: start(spec),
      ledger: ledger,
      crashes: crashes,
      runs: %{},
      submissions: [],
      decisions: [],
      seen: %{},
      rewound: MapSet.new(),
      log: []
    }

    try do
      state =
        Enum.reduce(1..actions, state, fn n, state ->
          state = act(state, n)
          check(state)
        end)

      state = settle(state)
      final(state)
      summary(state)
    after
      :logger.remove_handler(handler)
      stop_supervised(:loom)
    end
  end

  ## Instance

  defp start(spec), do: start_supervised!(Supervisor.child_spec({Loom, spec}, id: :loom))

  defp durable?(spec), do: match?({:postgres, _}, spec[:storage])

  ## Random workflows

  defp definition(n) do
    count = Enum.random(1..5)

    Enum.reduce(1..count, {new("fuzz-#{n}"), []}, fn k, {d, ids} ->
      id = "s#{k}"

      deps =
        if ids == [], do: [], else: Enum.take_random(ids, Enum.random(0..min(2, length(ids))))

      d =
        case Enum.random([:work, :work, :charge, :charge, :sleep, :gate, :wait]) do
          :work ->
            fail = Enum.random([0, 0, 0, 1, 2])
            retry = if fail > 0, do: [retry: %{max_attempts: 3, initial_delay_ms: 50}], else: []

            Loom.Workflow.operation(
              d,
              id,
              "work",
              "1",
              [input: %{"name" => id, "fail" => fail}, dependencies: deps] ++ retry
            )

          :charge ->
            Loom.Workflow.operation(d, id, "charge", "1",
              input: %{"calls" => Enum.random(1..3)},
              dependencies: deps
            )

          :sleep ->
            Loom.Workflow.sleep(d, id, Enum.random([50, 200, 600]), dependencies: deps)

          :gate ->
            Loom.Workflow.gate(d, id, "review", dependencies: deps)

          :wait ->
            Loom.Workflow.wait(d, id, "go", 600_000, deps)
        end

      {d, ids ++ [id]}
    end)
    |> elem(0)
  end

  defp new(name),
    do: Loom.Workflow.new(name, definition_version: "1", policy_version: "1", limits: @limits)

  ## Actions

  defp act(state, n) do
    weighted = [
      {:submit, 6},
      {:resubmit, 2},
      {:decide, 5},
      {:redecide, 1},
      {:signal, 4},
      {:cancel, 1},
      {:pause, 2},
      {:unpause, 3},
      {:rewind, 2},
      {:resume, 3},
      {:fault, 3},
      {:tick, 4}
    ]

    weighted = if durable?(state.spec), do: [{:restart, 1} | weighted], else: weighted
    action = pick(weighted)
    {result, state} = run_action(action, state, n)
    check_shape(state, action, result)
    %{state | log: [{n, action, summarize(result)} | state.log]}
  end

  defp pick(weighted) do
    total = Enum.sum(Enum.map(weighted, &elem(&1, 1)))
    roll = :rand.uniform(total)

    Enum.reduce_while(weighted, roll, fn {action, w}, left ->
      if left <= w, do: {:halt, action}, else: {:cont, left - w}
    end)
  end

  defp run_action(:submit, state, n) do
    command = Loom.Workflow.submission(definition(n), "sub-#{n}", "run-#{n}", %{})
    result = Loom.submit(state.i, @context, command)

    case result do
      {:ok, %{workflow_id: run} = receipt} ->
        {result,
         %{
           state
           | runs: Map.put(state.runs, run, true),
             submissions: [{command, receipt} | state.submissions]
         }}

      _ ->
        {result, state}
    end
  end

  defp run_action(:resubmit, %{submissions: []} = state, _), do: {:skip, state}

  defp run_action(:resubmit, state, _) do
    {command, receipt} = Enum.random(state.submissions)
    result = Loom.submit(state.i, @context, command)

    unless result == {:ok, receipt} do
      fail!(
        state,
        "resubmitting #{command.command_id} returned #{inspect(result)}, " <>
          "first receipt #{inspect(receipt)}"
      )
    end

    {result, state}
  end

  defp run_action(:decide, state, n) do
    with {:ok, snap, step} <- waiting(state, &(&1.status == :waiting_gate)),
         {:ok, command} <-
           Loom.Workflow.decision(
             snap,
             step.id,
             "decide-#{n}",
             Enum.random([:approve, :approve, :reject]),
             "r"
           ) do
      result = Loom.decide_gate(state.i, @context, command)

      decisions =
        if match?({:ok, _}, result),
          do: [{command, result} | state.decisions],
          else: state.decisions

      {result, %{state | decisions: decisions}}
    else
      _ -> {:skip, state}
    end
  end

  defp run_action(:redecide, %{decisions: []} = state, _), do: {:skip, state}

  defp run_action(:redecide, state, _) do
    {command, first} = Enum.random(state.decisions)
    result = Loom.decide_gate(state.i, @context, command)

    unless result == first do
      fail!(
        state,
        "repeating gate decision #{command.command_id} returned #{inspect(result)}, " <>
          "first #{inspect(first)}"
      )
    end

    {result, state}
  end

  defp run_action(:signal, state, n) do
    case waiting(state, &(&1.status == :waiting_signal)) do
      {:ok, snap, step} ->
        result =
          Loom.signal(state.i, @context, %{
            schema_version: 1,
            command_id: "signal-#{n}",
            workflow_id: snap.workflow_id,
            expected_revision: snap.revision,
            step_id: step.id,
            signal_name: "go",
            value: n
          })

        {result, state}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:cancel, state, n) do
    case live(state) do
      {:ok, snap} ->
        {Loom.cancel(state.i, @context, Loom.Workflow.cancellation(snap, "cancel-#{n}", "fuzz")),
         state}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:pause, state, n) do
    case live(state) do
      {:ok, snap} ->
        {Loom.pause(state.i, @context, %{
           schema_version: 1,
           command_id: "pause-#{n}",
           workflow_id: snap.workflow_id,
           reason: "fuzz"
         }), state}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:unpause, state, n) do
    case snapshots(state) |> Enum.filter(&(&1.status == :paused)) do
      [] ->
        {:skip, state}

      paused ->
        snap = Enum.random(paused)

        {Loom.unpause(state.i, @context, %{
           schema_version: 1,
           command_id: "unpause-#{n}",
           workflow_id: snap.workflow_id,
           reason: "fuzz"
         }), state}
    end
  end

  defp run_action(:rewind, state, n) do
    case snapshots(state) |> Enum.filter(&(&1.status in @terminal)) do
      [] ->
        {:skip, state}

      done ->
        snap = Enum.random(done)
        step = Enum.random(snap.steps)

        result =
          Loom.rewind(state.i, @context, %{
            schema_version: 1,
            command_id: "rewind-#{n}",
            workflow_id: snap.workflow_id,
            step_id: step.id
          })

        case result do
          {:ok, %{workflow_id: again}} ->
            {result,
             %{
               state
               | runs: Map.put(state.runs, again, true),
                 rewound: MapSet.put(state.rewound, snap.workflow_id)
             }}

          _ ->
            {result, state}
        end
    end
  end

  defp run_action(:resume, state, n) do
    case snapshots(state) |> Enum.filter(&(&1.status == :suspended)) do
      [] ->
        {:skip, state}

      suspended ->
        snap = Enum.random(suspended)
        {Loom.resume(state.i, @context, Loom.Workflow.resumption(snap, "resume-#{n}")), state}
    end
  end

  defp run_action(:fault, state, _n) do
    case live(state) do
      {:ok, snap} ->
        steps = Enum.filter(snap.steps, &(&1.kind == :operation))

        fault =
          case steps do
            [] ->
              nil

            _ ->
              step = Enum.random(steps)

              Enum.random([
                %{
                  kind: :crash,
                  key: "charge-#{Enum.random(1..3)}",
                  at: Enum.random([:before_call, :after_call, :after_commit]),
                  workflow_id: snap.workflow_id,
                  step: step.id
                },
                %{
                  kind: :outcome,
                  step: step.id,
                  workflow_id: snap.workflow_id,
                  outcome: Enum.random([:uncertain, :failed])
                }
              ])
          end

        if fault,
          do: {Loom.Testing.inject_fault(state.i, fault), state},
          else: {:skip, state}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:tick, state, _) do
    Process.sleep(Enum.random([20, 80, 250]))
    {:skip, state}
  end

  defp run_action(:restart, state, _) do
    :ok = stop_supervised(:loom)
    {:skip, %{state | i: start(state.spec)}}
  end

  ## Observation

  defp snapshots(state) do
    for run <- Map.keys(state.runs) do
      case Loom.get(state.i, @context, run) do
        {:ok, snap} -> snap
        other -> fail!(state, "get #{run} returned #{inspect(other)}")
      end
    end
  end

  defp live(state) do
    case Enum.reject(snapshots(state), &(&1.status in @terminal)) do
      [] -> :none
      live -> {:ok, Enum.random(live)}
    end
  end

  defp waiting(state, pred) do
    candidates =
      for snap <- snapshots(state), step <- snap.steps, pred.(step), do: {snap, step}

    case candidates do
      [] ->
        :none

      _ ->
        {snap, step} = Enum.random(candidates)
        {:ok, snap, step}
    end
  end

  ## Invariants

  # Every command answers {:ok, _} or {:error, %{code: atom}}; never a crash or
  # another shape.
  defp check_shape(_state, _action, :skip), do: :ok
  defp check_shape(_state, _action, {:ok, _}), do: :ok
  defp check_shape(_state, _action, {:error, %{code: code}}) when is_atom(code), do: :ok

  defp check_shape(state, action, result),
    do: fail!(state, "#{action} returned an unexpected shape: #{inspect(result)}")

  defp check(state) do
    seen =
      Enum.reduce(snapshots(state), state.seen, fn snap, seen ->
        run = snap.workflow_id
        before = Map.get(seen, run)

        if before do
          if snap.revision < before.revision,
            do: fail!(state, "#{run} revision went back: #{before.revision} -> #{snap.revision}")

          if before.status in @terminal and snap.status != before.status,
            do: fail!(state, "#{run} left terminal #{before.status} for #{snap.status}")
        end

        check_events(state, run, snap.revision)
        Map.put(seen, run, %{revision: snap.revision, status: snap.status})
      end)

    check_crashes(state)
    check_attempts(state)
    %{state | seen: seen}
  end

  # Event sequences are run revisions: strictly increasing, never past the run.
  defp check_events(state, run, revision) do
    case Loom.events(state.i, @context, run, limit: 100) do
      {:ok, %{events: events}} ->
        sequences = Enum.map(events, & &1.sequence)

        unless sequences == Enum.uniq(Enum.sort(sequences)),
          do: fail!(state, "#{run} event sequences are not increasing: #{inspect(sequences)}")

        # Read the run after its events: the run may move on in between.
        {:ok, %{revision: now}} = Loom.get(state.i, @context, run)

        if sequences != [] and List.last(sequences) > max(now, revision),
          do: fail!(state, "#{run} has event #{List.last(sequences)} past revision #{now}")

      other ->
        fail!(state, "events #{run} returned #{inspect(other)}")
    end
  end

  defp check_attempts(state) do
    twice =
      :ets.select(state.ledger, [
        {{{:attempt, :"$1"}, :"$2"}, [{:>, :"$2", 1}], [{{:"$1", :"$2"}}]}
      ])

    if twice != [], do: fail!(state, "attempts executed more than once: #{inspect(twice)}")
  end

  defp check_crashes(state) do
    case :ets.tab2list(state.crashes) |> Enum.reject(&expected_crash?/1) do
      [] -> :ok
      [{_, event} | _] -> fail!(state, "engine error report: #{format_event(event)}")
    end
  end

  # An injected crash kills an embedded attempt's process on purpose.
  defp expected_crash?({_, event}), do: format_event(event) =~ "fault_injected"

  defp format_event(%{msg: {:report, report}}),
    do: inspect(report, limit: 60, printable_limit: 2000)

  defp format_event(%{msg: {:string, s}}), do: IO.chardata_to_string(s)

  defp format_event(%{msg: {format, args}}),
    do: :io_lib.format(format, args) |> IO.chardata_to_string()

  defp format_event(event), do: inspect(event, limit: 60)

  ## Settling: give every run what it waits for until all have finished.

  defp settle(state), do: settle(state, 1)

  defp settle(state, round) when round > 300 do
    stuck =
      snapshots(state)
      |> Enum.reject(&(&1.status in @terminal))
      |> Enum.map(&{&1.workflow_id, &1.status, Enum.map(&1.steps, fn s -> {s.id, s.status} end)})

    details =
      for {run, _, _} <- stuck do
        {:ok, snap} = Loom.get(state.i, @context, run)
        {:ok, %{events: events}} = Loom.events(state.i, @context, run, limit: 100)

        "#{run}\n  continuation: #{inspect(Map.get(snap, :continuation), limit: 40)}\n" <>
          "  steps: #{inspect(Enum.map(snap.steps, &Map.take(&1, [:id, :status, :attempts])), limit: 60, printable_limit: 500)}\n" <>
          "  events: #{Enum.map_join(events, ", ", &"#{&1.sequence}:#{&1.type}")}"
      end

    fail!(
      state,
      "runs never finished: #{inspect(stuck, limit: :infinity)}\n" <> Enum.join(details, "\n")
    )
  end

  defp settle(state, round) do
    :ok = Loom.Testing.clear_faults(state.i)
    live = Enum.reject(snapshots(state), &(&1.status in @terminal))

    if live == [] do
      state
    else
      Enum.each(live, &nudge(state, &1, round))
      Process.sleep(50)
      settle(check(state), round + 1)
    end
  end

  defp nudge(state, snap, round) do
    id = "settle-#{round}-#{snap.workflow_id}"

    cond do
      snap.status == :paused ->
        Loom.unpause(state.i, @context, %{
          schema_version: 1,
          command_id: id,
          workflow_id: snap.workflow_id,
          reason: "settle"
        })

      snap.status == :suspended ->
        recover(state, snap, id)

      true ->
        for step <- snap.steps do
          case step.status do
            :waiting_gate ->
              {:ok, command} = Loom.Workflow.decision(snap, step.id, id <> step.id, :approve, "r")
              Loom.decide_gate(state.i, @context, command)

            :waiting_signal ->
              Loom.signal(state.i, @context, %{
                schema_version: 1,
                command_id: id <> step.id,
                workflow_id: snap.workflow_id,
                expected_revision: snap.revision,
                step_id: step.id,
                signal_name: "go",
                value: "settle"
              })

            _ ->
              :ok
          end
        end
    end
  end

  # An operator's recovery of a suspended run: inspect each uncertain attempt,
  # then resume (verified complete) or retry (verified safe to repeat).
  defp recover(state, snap, id) do
    uncertain =
      for step <- snap.steps,
          step.status == :uncertain,
          attempt <- Enum.take(step.attempts, -1),
          do: {step, attempt}

    case uncertain do
      # Nothing unknown is left: continue the run, or end it when it cannot go on.
      [] ->
        with {:error, _} <- Loom.resume(state.i, @context, Loom.Workflow.resumption(snap, id)) do
          Loom.cancel(state.i, @context, Loom.Workflow.cancellation(snap, id <> "-c", "settle"))
        end

      _ ->
        for {step, attempt} <- uncertain do
          case get_in(attempt, [:reconciliation, :status]) do
            :not_checked ->
              Loom.reconcile(
                state.i,
                @context,
                Loom.Workflow.reconciliation(snap, step.id, attempt.attempt_id, id <> "-inspect")
              )

            _ ->
              if snap.continuation.retry.eligible,
                do:
                  Loom.retry(
                    state.i,
                    @context,
                    Loom.Workflow.retry(snap, step.id, attempt.attempt_id, id <> "-retry")
                  )
          end
        end
    end
  end

  ## Final checks on finished runs

  defp final(state) do
    for snap <- snapshots(state),
        snap.status == :completed,
        step <- snap.steps,
        output <- [Map.get(step, :output)],
        is_map(output),
        charges <- [output["charges"]],
        is_list(charges),
        charge <- charges do
      held = :ets.lookup(state.ledger, {:provider, charge["key"]})

      unless held == [{{:provider, charge["key"]}, charge["id"]}],
        do:
          fail!(
            state,
            "#{snap.workflow_id}/#{step.id} recorded #{inspect(charge)}, provider holds #{inspect(held)}"
          )
    end

    :ok
  end

  ## Reporting

  # One line per seed, to see that a scenario really exercised the engine.
  defp summary(state) do
    actions =
      state.log
      |> Enum.frequencies_by(fn {_, action, result} -> {action, result} end)
      |> Enum.reject(fn {{_, result}, _} -> result == :skip end)
      |> Enum.sort()
      |> Enum.map_join(" ", fn {{action, result}, n} -> "#{action}:#{result}=#{n}" end)

    finals =
      snapshots(state) |> Enum.frequencies_by(& &1.status) |> Enum.sort() |> inspect()

    ignored = :ets.info(state.crashes, :size)

    IO.puts(
      "seed #{state.seed}: #{map_size(state.runs)} runs #{finals} reports=#{ignored} | #{actions}"
    )
  end

  defp summarize({:ok, _}), do: :ok
  defp summarize({:error, %{code: code}}), do: code
  defp summarize(other), do: other

  defp fail!(state, message) do
    trail =
      state.log
      |> Enum.take(25)
      |> Enum.reverse()
      |> Enum.map_join("\n", fn {n, action, result} ->
        "  #{n}. #{action} -> #{inspect(result)}"
      end)

    flunk("seed #{state.seed}: #{message}\nlast actions:\n#{trail}")
  end
end
