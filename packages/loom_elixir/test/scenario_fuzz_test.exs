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
            Loom.Journal.step(
              options,
              "charge-#{n}",
              :idempotent_mutation,
              %{"n" => n},
              fn %{idempotency_key: key} ->
                id = "ch-#{System.unique_integer([:positive])}"
                :ets.insert_new(ledger, {{:provider, key}, id})
                [{_, held}] = :ets.lookup(ledger, {:provider, key})
                {:ok, %{"key" => key, "id" => held}}
              end,
              if(envelope.input["step"]["undo"],
                do: [compensate: %{operation: "undo", operation_version: "1"}],
                else: []
              )
            )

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

  # A read-only lookup, cacheable across runs: its output is a function of its
  # input alone, so a cached result for another input is visible as a wrong key.
  defmodule Lookup do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger}) do
      :ets.update_counter(ledger, {:attempt, envelope.attempt_id}, 1, {nil, 0})
      key = envelope.input["step"]["key"]
      output = %{"key" => key, "items" => Enum.map(1..key, &"item-#{&1}")}
      :ets.insert(ledger, {{:result, envelope.attempt_id}, output})
      Loom.Operation.result(envelope, :completed, output, receipt_ref: "r")
    end

    def inspect(envelope, %{ledger: ledger}) do
      case :ets.lookup(ledger, {:result, envelope.attempt_id}) do
        [{_, output}] -> Loom.Operation.result(envelope, :completed, output, receipt_ref: "r")
        [] -> Loom.Operation.result(envelope, :safely_retryable, %{}, receipt_ref: "r")
      end
    end
  end

  # A saga undo. Records each undo it performs, to check what was undone.
  defmodule Undo do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger}) do
      :ets.update_counter(ledger, {:attempt, envelope.attempt_id}, 1, {nil, 0})
      undo = envelope.input["step"]
      :ets.insert(ledger, {{:undo, envelope.attempt_id}, undo})
      :ets.insert(ledger, {{:result, envelope.attempt_id}, :completed, "undo"})

      Loom.Operation.result(envelope, :completed, %{"undone" => undo["step_id"]},
        receipt_ref: "r"
      )
    end

    def inspect(envelope, %{ledger: ledger}) do
      case :ets.lookup(ledger, {:result, envelope.attempt_id}) do
        [_] -> Loom.Operation.result(envelope, :completed, %{}, receipt_ref: "r")
        [] -> Loom.Operation.result(envelope, :safely_retryable, %{}, receipt_ref: "r")
      end
    end
  end

  # A journaled session that continues as a new run until it has had `turns`
  # turns, as a long agent does to start over with a fresh journal.
  defmodule Session do
    @behaviour Loom.Operation
    def execute(envelope, %{ledger: ledger} = options) do
      :ets.update_counter(ledger, {:attempt, envelope.attempt_id}, 1, {nil, 0})
      turn = envelope.input["workflow"]["turn"] || 1

      {:ok, _} =
        Loom.Journal.step(options, "turn", :read_only, fn -> {:ok, %{"turn" => turn}} end)

      if turn < envelope.input["step"]["turns"] do
        Loom.Journal.continue_as_new(options, %{"turn" => turn + 1})
      else
        :ets.insert(ledger, {{:result, envelope.attempt_id}, :completed, "session"})
        Loom.Operation.result(envelope, :completed, %{"final" => turn}, receipt_ref: "r")
      end
    end

    def inspect(envelope, _),
      do: Loom.Operation.result(envelope, :safely_retryable, %{}, receipt_ref: "r")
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
        {"lookup", "1"} => %{module: Lookup, options: options, effect: :read_only},
        {"undo", "1"} => %{module: Undo, options: options, effect: :idempotent_mutation},
        {"session", "1"} => %{
          module: Session,
          options: options,
          effect: :read_only,
          journaled: true
        },
        {"charge", "1"} => %{
          module: Charge,
          options: options,
          effect: :idempotent_mutation,
          journaled: true
        }
      }
    ]

    # Each scenario has a scope of its own, so scenarios sharing a database
    # never see each other's runs or command IDs.
    ctx = put_in(@context.scope.resource, "fuzz-#{seed}-#{System.unique_integer([:positive])}")

    state = %{
      ctx: ctx,
      seed: seed,
      spec: spec,
      i: start(spec),
      ledger: ledger,
      crashes: crashes,
      runs: %{},
      defs: %{},
      cancelled: MapSet.new(),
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

  @undo %{operation: "undo", operation_version: "1"}

  defp definition(n) do
    count = Enum.random(1..5)

    Enum.reduce(1..count, {new("fuzz-#{n}"), []}, fn k, {d, ids} ->
      id = "s#{k}"

      deps =
        if ids == [], do: [], else: Enum.take_random(ids, Enum.random(0..min(2, length(ids))))

      lookups = for s <- d.steps, s[:operation] == "lookup", do: s.id

      kinds =
        [:work, :work, :charge, :charge, :sleep, :gate, :wait, :lookup, :child, :session] ++
          [:timed_wait] ++
          if(lookups == [], do: [], else: [:map, :map])

      d =
        case Enum.random(kinds) do
          :work ->
            fail = Enum.random([0, 0, 0, 1, 2])
            retry = if fail > 0, do: [retry: %{max_attempts: 3, initial_delay_ms: 50}], else: []
            undo = if Enum.random(1..3) == 1, do: [compensate: @undo], else: []

            Loom.Workflow.operation(
              d,
              id,
              "work",
              "1",
              [input: %{"name" => id, "fail" => fail}, dependencies: deps] ++ retry ++ undo
            )

          :charge ->
            Loom.Workflow.operation(d, id, "charge", "1",
              input: %{"calls" => Enum.random(1..3), "undo" => Enum.random([true, false])},
              dependencies: deps
            )

          :lookup ->
            cache =
              Enum.random([
                [],
                [cache: %{ttl_ms: 60_000}],
                [cache: %{ttl_ms: 60_000, key: [["step", "key"]]}],
                [cache: %{ttl_ms: 60_000, key: [["step", "key"]]}]
              ])

            Loom.Workflow.operation(
              d,
              id,
              "lookup",
              "1",
              [input: %{"key" => Enum.random(1..3)}, dependencies: deps] ++ cache
            )

          :child ->
            Loom.Workflow.child(d, id, child_definition(), %{}, deps)

          :session ->
            Loom.Workflow.operation(d, id, "session", "1",
              input: %{"turns" => Enum.random(1..3)},
              dependencies: deps
            )

          # A wait that may time out and go on, and a branch that runs only then.
          :timed_wait ->
            d
            |> Loom.Workflow.wait(id, "go", Enum.random([150, 400, 600_000]), deps,
              on_timeout: :continue
            )
            |> Loom.Workflow.operation(id <> "b", "work", "1",
              input: %{"name" => id <> "b", "fail" => 0},
              dependencies: [id],
              run_if: Loom.Workflow.run_if(id, ["timed_out"], true)
            )

          :map ->
            from = Enum.random(lookups)

            Loom.Workflow.map(d, id, child_definition(), {from, ["items"]},
              max_items: 4,
              dependencies: Enum.uniq([from | deps]),
              on_item_failure: Enum.random([:fail, :continue])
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

  # A small child run: some work, sometimes waiting for a signal first.
  defp child_definition do
    c =
      new("fuzz-child")
      |> Loom.Workflow.operation("c1", "work", "1",
        input: %{"name" => "c1", "fail" => Enum.random([0, 0, 1])},
        retry: %{max_attempts: 3, initial_delay_ms: 50}
      )

    if Enum.random([true, false]), do: Loom.Workflow.wait(c, "c2", "go", 600_000, ["c1"]), else: c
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
      {:tick, 4},
      {:clear_cache, 1},
      {:fork, 2},
      {:move_timer, 2},
      {:breakpoint, 2},
      {:resolve, 1}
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
    d = definition(n)
    command = Loom.Workflow.submission(d, "sub-#{n}", "run-#{n}", %{})
    result = Loom.submit(state.i, state.ctx, command)

    case result do
      {:ok, %{workflow_id: run} = receipt} ->
        {result,
         %{
           state
           | runs: Map.put(state.runs, run, true),
             defs: Map.put(state.defs, run, d),
             submissions: [{command, receipt} | state.submissions]
         }}

      _ ->
        {result, state}
    end
  end

  defp run_action(:resubmit, %{submissions: []} = state, _), do: {:skip, state}

  defp run_action(:resubmit, state, _) do
    {command, receipt} = Enum.random(state.submissions)
    result = Loom.submit(state.i, state.ctx, command)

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
      result = Loom.decide_gate(state.i, state.ctx, command)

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
    result = Loom.decide_gate(state.i, state.ctx, command)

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
          Loom.signal(state.i, state.ctx, %{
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
        result =
          Loom.cancel(state.i, state.ctx, Loom.Workflow.cancellation(snap, "cancel-#{n}", "fuzz"))

        {result, cancelled(state, snap.workflow_id, result)}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:pause, state, n) do
    case live(state) do
      {:ok, snap} ->
        {Loom.pause(state.i, state.ctx, %{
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

        {Loom.unpause(state.i, state.ctx, %{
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
        {command, corrections} = again_command(state, snap, step, "rewind-#{n}")
        result = Loom.rewind(state.i, state.ctx, command)
        {result, again(state, result, snap.workflow_id, corrections)}
    end
  end

  defp run_action(:fork, state, n) do
    case live(state) do
      {:ok, snap} ->
        step = Enum.random(snap.steps)
        {command, corrections} = again_command(state, snap, step, "fork-#{n}")
        result = Loom.fork(state.i, state.ctx, command)
        {result, again(state, result, snap.workflow_id, corrections)}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:move_timer, state, n) do
    case waiting(state, &(&1.status in [:sleeping, :waiting_signal])) do
      {:ok, snap, step} ->
        {Loom.reschedule_timer(state.i, state.ctx, %{
           schema_version: 1,
           command_id: "timer-#{n}",
           workflow_id: snap.workflow_id,
           step_id: step.id,
           delay_ms: Enum.random([0, 100, 2_000, 60_000]),
           reason: "fuzz"
         }), state}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:breakpoint, state, n) do
    case live(state) do
      {:ok, snap} ->
        ids = for s <- snap.steps, s.kind == :operation, do: s.id
        stops = Enum.take_random(ids, Enum.random(0..length(ids)))

        {Loom.set_breakpoints(state.i, state.ctx, %{
           command_id: "bp-#{n}",
           workflow_id: snap.workflow_id,
           breakpoints:
             Enum.map(stops, fn id ->
               if Enum.random([true, false]),
                 do: %{step_id: id},
                 else: %{step_id: id, key_prefix: "charge-"}
             end)
         }), state}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:resolve, state, n) do
    case waiting(state, &(&1.status in [:sleeping, :waiting_signal])) do
      {:ok, snap, step} ->
        outcome = Enum.random([:completed, :skipped])

        {Loom.resolve_step(
           state.i,
           state.ctx,
           Map.merge(
             %{
               schema_version: 1,
               command_id: "resolve-#{n}",
               workflow_id: snap.workflow_id,
               step_id: step.id,
               outcome: outcome,
               reason: "fuzz"
             },
             if(outcome == :completed, do: %{output: %{"resolved" => n}}, else: %{})
           )
         ), state}

      _ ->
        {:skip, state}
    end
  end

  defp run_action(:resume, state, n) do
    case snapshots(state) |> Enum.filter(&(&1.status == :suspended)) do
      [] ->
        {:skip, state}

      suspended ->
        snap = Enum.random(suspended)
        {Loom.resume(state.i, state.ctx, Loom.Workflow.resumption(snap, "resume-#{n}")), state}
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

  defp run_action(:clear_cache, state, _) do
    {Loom.clear_step_cache(state.i, state.ctx, "step:lookup@1"), state}
  end

  defp run_action(:tick, state, _) do
    Process.sleep(Enum.random([20, 80, 250]))
    {:skip, state}
  end

  defp run_action(:restart, state, _) do
    :ok = stop_supervised(:loom)
    {:skip, %{state | i: start(state.spec)}}
  end

  # A rewind or fork command: random journal mode and, sometimes, a corrected
  # input for one operation step, which the new run's definition then carries.
  defp again_command(state, snap, step, id) do
    d = state.defs[snap.workflow_id]

    correctable =
      if d, do: for(s <- d.steps, s[:operation] in ["work", "lookup", "charge"], do: s), else: []

    corrections =
      if correctable != [] and Enum.random([true, false]) do
        s = Enum.random(correctable)

        input =
          case s.operation do
            "work" -> %{s.input | "fail" => 0}
            "lookup" -> %{s.input | "key" => Enum.random(1..3)}
            "charge" -> %{s.input | "calls" => Enum.random(1..3)}
          end

        [%{step_id: s.id, input: input}]
      else
        []
      end

    command =
      %{
        schema_version: 1,
        command_id: id,
        workflow_id: snap.workflow_id,
        step_id: step.id,
        journal: Enum.random([:reuse, :fresh])
      }
      |> then(&if corrections == [], do: &1, else: Map.put(&1, :step_inputs, corrections))

    {command, corrections}
  end

  defp again(state, {:ok, %{workflow_id: new}}, from, corrections) do
    defs =
      case state.defs do
        %{^from => d} ->
          steps =
            Enum.map(d.steps, fn s ->
              case Enum.find(corrections, &(&1.step_id == s.id)) do
                nil -> s
                c -> %{s | input: c.input}
              end
            end)

          Map.put(state.defs, new, %{d | steps: steps})

        _ ->
          state.defs
      end

    %{
      state
      | runs: Map.put(state.runs, new, true),
        defs: defs,
        rewound: MapSet.put(state.rewound, from)
    }
  end

  defp again(state, _, _, _), do: state

  defp cancelled(state, run, {:ok, _}), do: %{state | cancelled: MapSet.put(state.cancelled, run)}
  defp cancelled(state, _, _), do: state

  ## Observation

  # Child, map item and compensation runs are runs too: find every run so the
  # actions and invariants cover them.
  defp discover(state), do: discover(state, "")

  defp discover(state, after_id) do
    case Loom.list(state.i, state.ctx, after_id: after_id, limit: 100) do
      {:ok, %{workflows: page, has_more: more}} ->
        runs = Enum.reduce(page, state.runs, &Map.put_new(&2, &1.workflow_id, true))
        state = %{state | runs: runs}
        if more, do: discover(state, List.last(page).workflow_id), else: state

      other ->
        fail!(state, "list returned #{inspect(other)}")
    end
  end

  defp snapshots(state) do
    for run <- Map.keys(state.runs) do
      case Loom.get(state.i, state.ctx, run) do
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
    state = discover(state)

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
    case Loom.events(state.i, state.ctx, run, limit: 100) do
      {:ok, %{events: events}} ->
        sequences = Enum.map(events, & &1.sequence)

        unless sequences == Enum.uniq(Enum.sort(sequences)),
          do: fail!(state, "#{run} event sequences are not increasing: #{inspect(sequences)}")

        # Read the run after its events: the run may move on in between.
        {:ok, %{revision: now}} = Loom.get(state.i, state.ctx, run)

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
        {:ok, snap} = Loom.get(state.i, state.ctx, run)
        {:ok, %{events: events}} = Loom.events(state.i, state.ctx, run, limit: 100)

        cancel =
          Loom.cancel(
            state.i,
            state.ctx,
            Loom.Workflow.cancellation(snap, "probe-cancel", "probe")
          )

        resume = Loom.resume(state.i, state.ctx, Loom.Workflow.resumption(snap, "probe-resume"))

        "#{run}\n  cancel: #{inspect(cancel)} resume: #{inspect(resume)}\n" <>
          "  attempts: #{inspect(for s <- snap.steps, a <- s.attempts, do: {s.id, a.attempt_id, a.status, a.reconciliation.status, a.reconciliation.outcome, a.retry.status})}\n" <>
          "  continuation: #{inspect(Map.get(snap, :continuation), limit: 40)}\n" <>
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
    snaps = snapshots(state)
    live = Enum.reject(snaps, &(&1.status in @terminal))

    # A compensation run starts after its run ended, when its notification is
    # delivered: wait for it to be there too.
    pending =
      for s <- snaps,
          %{workflow_id: undo} <- [compensation_of(s)],
          not Map.has_key?(state.runs, undo),
          do: undo

    if live == [] and pending == [] do
      state
    else
      Enum.each(live, &nudge(state, &1, round))
      if live == [], do: Process.sleep(100)
      Process.sleep(50)
      settle(check(state), round + 1)
    end
  end

  defp compensation_of(snap) do
    case Map.get(snap, :compensation, :null) do
      %{workflow_id: _} = c -> c
      id when is_binary(id) -> %{workflow_id: id}
      _ -> nil
    end
  end

  defp nudge(state, snap, round) do
    id = "settle-#{round}-#{snap.workflow_id}"

    cond do
      snap.status == :paused ->
        Loom.unpause(state.i, state.ctx, %{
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
              Loom.decide_gate(state.i, state.ctx, command)

            :sleeping ->
              Loom.reschedule_timer(state.i, state.ctx, %{
                schema_version: 1,
                command_id: id <> step.id <> "-wake",
                workflow_id: snap.workflow_id,
                step_id: step.id,
                delay_ms: 0,
                reason: "settle"
              })

            :waiting_signal ->
              Loom.signal(state.i, state.ctx, %{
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
        resume_or_cancel(state, snap, id)

      _ ->
        for {step, attempt} <- uncertain do
          case get_in(attempt, [:reconciliation, :status]) do
            :not_checked ->
              Loom.reconcile(
                state.i,
                state.ctx,
                Loom.Workflow.reconciliation(snap, step.id, attempt.attempt_id, id <> "-inspect")
              )

            :checked ->
              if snap.continuation.retry.eligible,
                do:
                  Loom.retry(
                    state.i,
                    state.ctx,
                    Loom.Workflow.retry(snap, step.id, attempt.attempt_id, id <> "-retry")
                  ),
                else: resume_or_cancel(state, snap, id)

            _ ->
              :ok
          end
        end
    end
  end

  # Continue a suspended run, or end it when it cannot go on (a rejected gate
  # or a failure blocks resuming): what an operator does once nothing is unknown.
  defp resume_or_cancel(state, snap, id) do
    with {:error, _} <- Loom.resume(state.i, state.ctx, Loom.Workflow.resumption(snap, id)) do
      result =
        Loom.cancel(
          state.i,
          state.ctx,
          Loom.Workflow.cancellation(snap, id <> "-c", "settle")
        )

      if match?({:ok, _}, result),
        do: :ets.insert(state.ledger, {{:settle_cancel, snap.workflow_id}})

      result
    end
  end

  ## Final checks on finished runs

  defp final(state) do
    snaps = Map.new(snapshots(state), &{&1.workflow_id, &1})
    check_lookups(state, snaps)
    check_undos(state, snaps)
    check_compensations(state, snaps)
    check_rewound_compensated(state, snaps)
    check_continued(state, snaps)
    check_branches(state, snaps)

    for snap <- Map.values(snaps),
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

  # A completed lookup, computed or reused from the cache, matches its own input.
  defp check_lookups(state, snaps) do
    for {run, d} <- state.defs,
        def_step <- d.steps,
        def_step[:operation] == "lookup",
        step <- snaps[run].steps,
        step.id == def_step.id,
        step.status == :completed do
      key = def_step.input["key"]

      unless match?(%{"key" => ^key}, step.output),
        do: fail!(state, "#{run}/#{step.id} with key #{key} has output #{inspect(step.output)}")
    end
  end

  # Every undo targets a run that ended without completing, and a step or
  # journaled call that declared an undo.
  defp check_undos(state, snaps) do
    for {{:undo, _}, undo} <- :ets.match_object(state.ledger, {{:undo, :_}, :_}) do
      target = snaps[undo["workflow_id"]]

      unless target && target.status in [:failed, :cancelled, :rejected],
        do: fail!(state, "undo of a run that did not fail: #{inspect(undo)}")

      declared =
        case state.defs[undo["workflow_id"]] do
          nil ->
            true

          d ->
            step = Enum.find(d.steps, &(&1.id == undo["step_id"]))

            step != nil and
              if undo["call"] == :null,
                do: Map.has_key?(step, :compensate),
                else: step[:operation] == "charge" and step.input["undo"] == true
        end

      unless declared, do: fail!(state, "undo of a step without one: #{inspect(undo)}")
    end
  end

  # A run that ended without completing after an undoable step completed is
  # compensated, and its compensation finishes unless an operator cancelled it.
  defp check_compensations(state, snaps) do
    for {run, d} <- state.defs,
        snap = snaps[run],
        snap.status in [:failed, :cancelled, :rejected],
        Enum.any?(d.steps, fn s ->
          Map.has_key?(s, :compensate) and
            Enum.any?(snap.steps, &(&1.id == s.id and &1.status == :completed))
        end) do
      case snap.compensation do
        %{workflow_id: undo} ->
          compensation_finished(state, snaps, run, undo)

        undo when is_binary(undo) ->
          compensation_finished(state, snaps, run, undo)

        other ->
          fail!(state, "#{run} ended #{snap.status} with no compensation: #{inspect(other)}")
      end
    end
  end

  # A rewind of a compensated run never reuses a step whose work the
  # compensation undid.
  defp check_rewound_compensated(state, snaps) do
    for snap <- Map.values(snaps),
        # A fork of a live run (forked_at_unix_ms) copies what the run had then,
        # before anything was undone.
        %{workflow_id: from} = rewound <- [Map.get(snap, :rewound_from)],
        not Map.has_key?(rewound, :forked_at_unix_ms),
        original = snaps[from],
        original != nil and Map.get(original, :compensation, :null) != :null,
        d = state.defs[from],
        d != nil,
        step <- snap.steps,
        Map.get(step, :reused) == true,
        declared = Enum.find(d.steps, &(&1.id == step.id)),
        Map.has_key?(declared, :compensate) or
          (declared[:operation] == "charge" and declared.input["undo"] == true),
        Enum.any?(original.steps, &(&1.id == step.id and &1.status == :completed)) do
      {:ok, %{events: events}} = Loom.events(state.i, state.ctx, from, limit: 100)

      fail!(
        state,
        "#{snap.workflow_id} reused #{step.id}, which the compensation of #{from} undid\n" <>
          "  rewound_from: #{inspect(snap.rewound_from)} created #{inspect(Map.get(snap, :created_at_unix_ms))}\n" <>
          "  original: #{original.status} compensation #{inspect(original.compensation)} " <>
          "#{inspect(Enum.map(original.steps, &{&1.id, &1.status}))}\n" <>
          "  events: #{Enum.map_join(events, ", ", &"#{&1.sequence}:#{&1.type}@#{Map.get(&1, :at_unix_ms, Map.get(&1, :at))}")}\n" <>
          "  new run steps: #{inspect(Enum.map(snap.steps, &{&1.id, &1.status, Map.get(&1, :reused)}))}"
      )
    end
  end

  # A continued run's successors are exactly the runs its own (not reused)
  # steps name, one per step that continued. An injected failure can end a step after it started
  # its successor: then that successor is named by nothing.
  defp check_continued(state, snaps) do
    successors =
      for snap <- Map.values(snaps),
          from = Map.get(snap, :continued_from, :null),
          from != :null,
          do: {from, snap.workflow_id}

    for {from, runs} <- Enum.group_by(successors, &elem(&1, 0), &elem(&1, 1)) do
      steps = snaps[from].steps

      # A reused step (rewind) keeps its recorded output, naming the successor
      # of the run it was copied from.
      named =
        for s <- steps,
            Map.get(s, :reused) != true,
            is_map(s.output),
            s.output["continued_as"],
            do: s.output["continued_as"]

      faulted =
        Enum.count(steps, &(is_map(&1.output) and &1.output["reason"] == "fault_injected"))

      # A run cancelled while a step was continuing cancels that successor.
      unnamed =
        Enum.reject(runs -- named, fn r ->
          snaps[from].status == :cancelled and snaps[r].status == :cancelled
        end)

      missing = named -- runs

      if missing != [] or length(unnamed) > faulted or length(Enum.uniq(named)) != length(named) do
        {:ok, %{events: events}} = Loom.events(state.i, state.ctx, from, limit: 100)

        fail!(
          state,
          "#{from} continued as #{inspect(runs)}; its steps name #{inspect(named)}\n" <>
            "  #{from}: #{snaps[from].status} " <>
            inspect(Enum.map(steps, &Map.take(&1, [:id, :status, :output])),
              limit: :infinity,
              printable_limit: 4000
            ) <>
            "\n  events: #{Enum.map_join(events, ", ", &"#{&1.sequence}:#{&1.type}")}" <>
            "\n  rewound_from: #{inspect(Map.get(snaps[from], :rewound_from))}" <>
            "\n  reused: #{inspect(for s <- steps, Map.get(s, :reused) == true, do: s.id)}" <>
            "\n  missing: #{inspect(for m <- missing, do: {m, Loom.get(state.i, state.ctx, m) |> elem(0), snaps[m] && snaps[m].continued_from})}"
        )
      end
    end
  end

  # A run_if branch ran exactly when its condition held.
  defp check_branches(state, snaps) do
    for snap <- Map.values(snaps),
        snap.status == :completed,
        branch <- snap.steps,
        String.ends_with?(branch.id, "b"),
        wait = Enum.find(snap.steps, &(&1.id == String.trim_trailing(branch.id, "b"))),
        wait != nil do
      timed_out = is_map(wait.output) and wait.output["timed_out"] == true

      expected =
        cond do
          wait.status == :skipped -> :skipped
          timed_out -> :completed
          true -> :skipped
        end

      unless branch.status == expected,
        do:
          fail!(
            state,
            "#{snap.workflow_id}/#{branch.id} is #{branch.status} after wait " <>
              "#{wait.status} #{inspect(wait.output)}"
          )
    end
  end

  defp compensation_finished(state, snaps, run, undo) do
    status = snaps[undo] && snaps[undo].status

    unless status == :completed or
             (status == :cancelled and
                (MapSet.member?(state.cancelled, undo) or
                   :ets.member(state.ledger, {:settle_cancel, undo}))),
           do: fail!(state, "compensation #{undo} of #{run} ended #{inspect(status)}")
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

    snaps = snapshots(state)
    finals = snaps |> Enum.frequencies_by(& &1.status) |> Enum.sort() |> inspect()

    kinds =
      snaps
      |> Enum.frequencies_by(fn s ->
        name = Map.get(s, :name, "?")

        cond do
          name =~ "compensation" -> :saga
          name == "fuzz-child" -> :child
          true -> :top
        end
      end)
      |> Enum.sort()
      |> Enum.map_join(",", fn {k, n} -> "#{k}=#{n}" end)

    cached =
      Enum.count(snaps, fn s ->
        Enum.any?(s.steps, &(Map.get(&1, :cached_from, :null) != :null))
      end)

    ignored = :ets.info(state.crashes, :size)

    IO.puts(
      "seed #{state.seed}: #{map_size(state.runs)} runs (#{kinds}) cached=#{cached} #{finals} " <>
        "reports=#{ignored} | #{actions}"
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
