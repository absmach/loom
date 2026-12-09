# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Workflow do
  @moduledoc """
  Builders for the versioned native workflow maps. Builders do not authorize work.

  Pass explicit versions, finite limits and command IDs. Definitions may choose
  `admission_policy: :suspend` to hold denied admission for explicit continuation;
  omitted or `:fail` keeps terminal denial. `versioning: :auto_upgrade` lets runs
  follow the current worker build instead of staying on the one current at their
  submission (`Loom.set_worker_build/3`). `validate/1` uses the
  engine's graph validator; submission also checks the instance operation registry.
  """

  def new(name, options) do
    options |> Map.new() |> Map.merge(%{schema_version: 1, name: name, steps: []})
  end

  @doc """
  Builds a run flow-control policy for `new/2`'s `flow:` option. Runs are grouped by
  the value at `key` (a path into the workflow input; runs without it share one
  group). Options, at least one of the first three required:

    * `max_running` (1–1000) — active runs per key. `strategy:` decides what a run
      over the limit does: `:queue` (default) waits; `:cancel_newest` is rejected
      with `:flow_limit_reached`; `:cancel_in_progress` cancels the oldest running
      runs and every queued one, and runs next. A superseded run that is
      suspended ends at once when its effects are settled; one with an effect
      still unknown stays suspended for an operator (as `Loom.cancel/3` would be
      refused), and the newer run starts once it ends.
    * `rate: %{limit: n, period_ms: ms}` — at most `n` starts per key in any window.
    * `debounce: %{wait_ms: ms, max_wait_ms: ms}` — a run waits `wait_ms`; a newer
      run with the same key cancels it as superseded, so only the last of a burst
      runs. `max_wait_ms` caps the total delay of a burst.
    * `max_queued` (1–1000, default 1000) — waiting runs per key; more are rejected
      with `:flow_queue_full`.

  Waiting runs have status `:held` and start in priority, then arrival order. Child
  runs of a parent follow their own definition's flow too.

      Loom.Workflow.new("summarize", flow: Loom.Workflow.flow(["user_id"], max_running: 1), ...)
  """
  def flow(key, options), do: options |> Map.new() |> Map.put(:key, key)

  @doc "Adds a bounded generate/verify loop. Operations use the normal registered contracts."
  def loop(workflow, id, generate, verify, options) do
    step =
      Map.merge(%{dependencies: [], max_no_progress: 2}, Map.new(options))
      |> Map.merge(%{id: id, kind: :loop, generate: generate, verify: verify})

    %{workflow | steps: workflow.steps ++ [step]}
  end

  @doc """
  Wait durably for one named signal, bounded by its timeout and the workflow deadline.

  Options: `on_timeout: :fail` (default) fails the step when the timeout passes;
  `on_timeout: :continue` completes it with output `%{"timed_out" => true}` so later
  steps can branch with `run_if`. `run_if` is accepted as for `operation/5`.
  `signal_schema:` (the `input_schema` subset, string keys) refuses a signal whose
  value does not satisfy it with `:signal_schema_mismatch`, so a malformed signal
  never wakes the step. A definition's `message_schema:` (an option of `new/2`) does
  the same for messages sent to the run's inbox (`:message_schema_mismatch`).
  """
  def wait(workflow, id, signal_name, timeout_ms, dependencies \\ [], options \\ []) do
    step =
      Map.merge(Map.new(options), %{
        id: id,
        kind: :wait,
        dependencies: dependencies,
        signal_name: signal_name,
        timeout_ms: timeout_ms
      })

    %{workflow | steps: workflow.steps ++ [step]}
  end

  @doc """
  Sleep durably for `duration_ms` (1 ms–7 days) without holding a worker or capacity.
  The absolute wake time commits when the step starts sleeping and is clamped to the
  workflow deadline. The step completes with `%{"woke_at_unix_ms" => ms}`.
  Options: `dependencies` and `run_if`.
  """
  def sleep(workflow, id, duration_ms, options \\ []) do
    step =
      Map.merge(%{dependencies: []}, Map.new(options))
      |> Map.merge(%{id: id, kind: :sleep, duration_ms: duration_ms})

    %{workflow | steps: workflow.steps ++ [step]}
  end

  @doc "Spawn and join a child definition under the ancestor budget and deadline."
  def child(workflow, id, definition, input, dependencies \\ [], options \\ []) do
    step =
      Map.merge(Map.new(options), %{
        id: id,
        kind: :child,
        dependencies: dependencies,
        definition: definition,
        input: input
      })

    %{workflow | steps: workflow.steps ++ [step]}
  end

  @doc """
  Fan out over a list: start one child run of `definition` per item of the list at
  `path` (a list of object keys) in the output of `from`, a direct dependency, and
  join them in order. Each child's input is the step's `:input` object (default
  `%{}`) with `"item"` and `"index"` added.

  The step completes with `%{"items" => [%{"status", "workflow_id", "output"}]}` in
  item order (`%{"items" => []}` for an empty list). It fails with reason
  `map_over_not_list` or `map_too_many_items` when the value is not a list of at
  most `max_items` (1..64). With `on_item_failure: :fail` (the default) the first
  failed or cancelled child stops the step: unstarted items are never submitted,
  running ones are cancelled, and the step fails with `map_item_failed` or
  `map_item_cancelled`. With `:continue` every child runs to the end and the
  output reports each child's status. A suspended child suspends the step.

  Children count against the child-tree limits as `max_items` children, and run
  under their own definition's flow control, which can bound how many run at once.

      Loom.Workflow.map(wf, "summaries", summarize, {"search", ["documents"]},
        max_items: 20, dependencies: ["search"], input: %{"style" => "brief"})

  Options: `max_items` (required), `dependencies` (must include `from`), `input`,
  `on_item_failure` and `run_if`.
  """
  def map(workflow, id, definition, {from, path}, options) do
    options = Map.new(options)
    {max_items, options} = Map.pop!(options, :max_items)

    step =
      Map.merge(%{dependencies: [from]}, options)
      |> Map.merge(%{
        id: id,
        kind: :map,
        definition: definition,
        over: %{step: from, path: path},
        max_items: max_items
      })

    %{workflow | steps: workflow.steps ++ [step]}
  end

  @doc """
  Builds a `run_if` condition on one direct dependency's output. The step runs only
  when the value at `path` (a list of object keys) satisfies the condition, by
  default equality: `run_if("score", ["value"], 0.8, op: :gte)`. Otherwise the step
  is `:skipped`: it runs no effect, and its dependents treat it as settled with `nil`
  output. A skipped dependency's paths are all missing. Operators are those of
  `Loom.EventTrigger.filter/3`.

      Loom.Workflow.operation(wf, "escalate", "notify.manager", "1",
        dependencies: ["review"], run_if: Loom.Workflow.run_if("review", ["timed_out"], true))
  """
  def run_if(step, path, value, options \\ []),
    do: Map.put(%{step: step, path: path}, Loom.EventTrigger.operator(options), value)

  @doc """
  A `run_if` on one dependency's output with a group of conditions
  (`Loom.EventTrigger.any_of/1` or `all_of/1`), for routing on several fields:

      run_if: Loom.Workflow.run_if("classify",
        Loom.EventTrigger.any_of([
          Loom.EventTrigger.filter(["intent"], ["refund", "chargeback"], op: :in),
          Loom.EventTrigger.filter(["confidence"], 0.6, op: :lt)
        ]))
  """
  def run_if(step, %{} = group) when is_map_key(group, :any_of) or is_map_key(group, :all_of),
    do: Map.put(group, :step, step)

  @doc """
  Adds an operation step. Options include `dependencies`, `input`, `repair`,
  `run_if`, `spawn` (child definitions a journaled operation may start at runtime,
  see `Loom.Journal.spawn/4`) and an automatic `retry` policy:

      retry: %{max_attempts: 3, initial_delay_ms: 1_000, backoff_factor: 2, max_delay_ms: 30_000}

  Retry applies only after a definite `:failed` result from a `:read_only` or
  `:idempotent_mutation` registration, or a `:billable` one registered with
  `automatic_retry: true` whose failed attempt has verified usage; submission
  rejects it otherwise. Attempt N waits `initial_delay_ms * backoff_factor^(N-1)`, capped by
  `max_delay_ms` (defaults 1,000 ms, factor 2, 60,000 ms). `max_attempts` counts
  the first attempt and cannot exceed `limits.max_attempts`. Uncertain outcomes
  still suspend for inspection; a worker can return `retryable: false` to make a
  failure final, or `retry_after_ms` to wait at least that long.

  `compensate` declares the step's undo, making the run a saga:

      compensate: %{operation: "payments.refund", operation_version: "1"}

  When the run ends failed, cancelled or rejected after this step completed (or
  with its outcome uncertain), Loom starts one compensation run (`compensation`
  in the run's summary, `compensates` in its own) that calls each undo, newest
  first, one after another. An undo step's input under `"step"` is
  `%{"workflow_id", "step_id", "call" => :null, "status" => "completed" |
  "uncertain", "input" => compensate input (default: this step's input),
  "output" => this step's output (`:null` when uncertain), "run_input"}`. An undo of a
  retryable registration retries 10 times by default; `retry:` (as above)
  overrides. An undo that outstanding capacity or the budget denies holds the
  compensation run, suspended, until it is resumed (it never fails for that).
  Journaled calls can register undos too (`Loom.Journal.step/6`).
  """
  def operation(workflow, id, operation, version, options \\ []) do
    step = Map.merge(%{dependencies: [], input: %{}}, Map.new(options))

    step =
      Map.merge(step, %{
        id: id,
        kind: :operation,
        operation: operation,
        operation_version: version
      })

    Map.update!(workflow, :steps, &(&1 ++ [step]))
  end

  @request_keys [:method, :path, :params, :query, :headers, :body, :form, :accept, :from]

  @doc """
  Adds a step that makes one HTTP request to a destination the host registered
  with `Loom.HTTP.operation/1` (under `destination`, version `version:`, default
  `"1"`). Request options become the step's input: `method`, `path`, `params`,
  `query`, `headers`, `body` or `form`, `accept` and `from` (see `Loom.HTTP`).
  The other options are the operation step's own: `dependencies`, `retry`,
  `run_if`, `timeout_ms`, `compensate`, ...

      Loom.Workflow.http(d, "fetch", "http.billing",
        method: "GET", path: "/v1/charges/{id}",
        from: %{"params.id" => ["dependencies", "charge", "body", "id"]},
        dependencies: ["charge"], retry: %{max_attempts: 3, initial_delay_ms: 500})
  """
  def http(workflow, id, destination, options) do
    {version, options} = Keyword.pop(options, :version, "1")
    {request, step} = Keyword.split(options, @request_keys)
    input = Map.new(request, fn {k, v} -> {Atom.to_string(k), v} end)
    operation(workflow, id, destination, version, Keyword.put(step, :input, input))
  end

  @doc """
  Adds a step that runs a workflow another team exposes as a service (the
  instance's `services:` option), in that service's scope and under its authority.
  Options: `dependencies`, `input` (static map), `input_from` (callee input field
  => path into this step's input: `["workflow", ...]`, `["dependencies", step, ...]`)
  and `run_if`. The step's output is `%{"service_workflow_id" => id, "output" =>
  final outputs}`; the caller cannot read the callee run itself.

      Loom.Workflow.service(d, "pay", "billing.charge",
        dependencies: ["quote"], input: %{"currency" => "EUR"},
        input_from: %{"amount" => ["dependencies", "quote", "amount"]})
  """
  def service(workflow, id, service, options \\ []) do
    step = Map.merge(%{dependencies: [], input: %{}}, Map.new(options))
    step = Map.merge(step, %{id: id, kind: :service, service: service})
    Map.update!(workflow, :steps, &(&1 ++ [step]))
  end

  def gate(workflow, id, policy, options \\ []) do
    step = Map.merge(%{dependencies: []}, Map.new(options))
    step = Map.merge(step, %{id: id, kind: :gate, policy: policy})
    Map.update!(workflow, :steps, &(&1 ++ [step]))
  end

  @doc "Returns the canonical content digest used to match a registered definition to runs."
  def digest(workflow), do: :loom_protocol.digest(:definition, workflow)

  def validate(workflow), do: :loom_protocol.validate(:definition, workflow)

  @doc """
  Builds a submission command. Pure builders like this one (`cancellation/3`, `resumption/2`,
  `reconciliation/4`, `retry/4`) return the command map; builders that check the snapshot locally
  and can refuse (`decision/5`) return `{:ok, command}` or `{:error, reason}`.

  Options: `priority:` (`:low`, `:normal` default, `:high` or `:critical`) orders
  flow-control queues, local step capacity and remote worker claims; it is part of
  the command's idempotency digest. `tags:` labels the run (at most 16). `ttl_ms:`
  (1 s to 30 days) cancels the run as expired if it is still held by flow control or
  a definition pause that long after submission. `idempotency_window_ms:` (1 s to
  365 days) makes the command ID deduplicate only that long after its run was
  created: within the window the same command returns that run, and afterwards it
  starts a new one (see `Loom.submit/3`). `start_at_unix_ms:` or `delay_ms:` (at
  most a year, not both) stores the run `held` until then; see `Loom.submit/3`.
  """
  def submission(workflow, command_id, host_run_id, input, options \\ []) do
    %{
      schema_version: 1,
      definition: workflow,
      command_id: command_id,
      host_run_id: host_run_id,
      input: input
    }
    |> Map.merge(
      Map.new(
        Keyword.take(options, [
          :priority,
          :tags,
          :ttl_ms,
          :idempotency_window_ms,
          :start_at_unix_ms,
          :delay_ms,
          :breakpoints
        ])
      )
    )
  end

  @doc """
  Builds a decision bound to a waiting gate from a previously authorized snapshot. Returns
  `{:ok, command}`, or `{:error, %{code: :gate_not_waiting}}` when that gate is not waiting.
  """
  def decision(snapshot, step_id, command_id, decision, receipt_ref) do
    case Enum.find(snapshot.steps, &(&1.id == step_id)) do
      %{status: :waiting_gate, gate: gate} ->
        command =
          Map.take(gate, [:gate_id, :candidate_digest, :evidence_digest, :policy_version])
          |> Map.merge(%{
            schema_version: 1,
            workflow_id: snapshot.workflow_id,
            expected_revision: snapshot.revision,
            command_id: command_id,
            decision: decision,
            receipt_ref: receipt_ref
          })

        :loom_protocol.validate(:gate_decision, command)

      _ ->
        {:error, %{schema_version: 1, code: :gate_not_waiting}}
    end
  end

  @doc "Build an exact-attempt retry schedule with an absolute not-before time."
  def schedule_retry(snapshot, step_id, attempt_id, command_id, not_before_unix_ms),
    do:
      Map.put(
        retry(snapshot, step_id, attempt_id, command_id),
        :not_before_unix_ms,
        not_before_unix_ms
      )

  @doc "Cancel the exact pending schedule shown in a reviewed snapshot."
  def cancel_retry(snapshot, command_id) do
    Map.put(
      resumption(snapshot, command_id),
      :schedule_command_id,
      snapshot.continuation.retry_schedule.command_id
    )
  end

  @doc "Build a retry request bound to the reviewed revision and original attempt."
  def retry(snapshot, step_id, attempt_id, command_id),
    do: reconciliation(snapshot, step_id, attempt_id, command_id)

  @doc "Build a continuation command bound to the reviewed workflow revision."
  def resumption(snapshot, command_id) do
    %{
      schema_version: 1,
      workflow_id: snapshot.workflow_id,
      expected_revision: snapshot.revision,
      command_id: command_id
    }
  end

  @doc "Build a cancellation bound to the reviewed workflow revision. Returns the command map."
  def cancellation(snapshot, command_id, reason) do
    %{
      schema_version: 1,
      workflow_id: snapshot.workflow_id,
      expected_revision: snapshot.revision,
      command_id: command_id,
      reason: reason
    }
  end

  @doc """
  Freeze retry candidates from 1..20 reviewed snapshots, including their exact
  continuation retry step/attempt identities. Native validation, current evidence
  and authorization decide eligibility; this builder does not grant it.
  """
  def bulk_retry(snapshots, command_id, reason) do
    command = bulk_cancellation(snapshots, command_id, reason)

    targets =
      Enum.zip_with(command.targets, snapshots, fn target, snapshot ->
        retry = snapshot.continuation.retry
        Map.merge(target, %{step_id: retry.step_id, attempt_id: retry.attempt_id})
      end)

    %{command | targets: targets}
  end

  @doc "Freeze 1..20 reviewed snapshots into a bulk cancellation command; native validation enforces bounds."
  def bulk_cancellation(snapshots, command_id, reason) do
    %{
      schema_version: 1,
      command_id: command_id,
      reason: reason,
      targets:
        Enum.map(snapshots, fn snapshot ->
          %{workflow_id: snapshot.workflow_id, expected_revision: snapshot.revision}
        end)
    }
  end

  @doc "Build a cancellation request for the exact reviewed external attempt."
  def effect_cancellation(snapshot, step_id, attempt_id, command_id),
    do: reconciliation(snapshot, step_id, attempt_id, command_id)

  @doc """
  Build an accounting correction for a reviewed attempt with known usage.

  `usage_microunits` is the replacement total, not a delta. The host must verify
  `receipt_ref` against the entire command and original operation evidence.
  """
  def usage_correction(
        snapshot,
        step_id,
        attempt_id,
        command_id,
        usage_microunits,
        receipt_ref,
        reason
      ) do
    step = Enum.find(snapshot.steps, &(&1.id == step_id))
    attempt = step && Enum.find(step.attempts, &(&1.attempt_id == attempt_id))

    case attempt do
      %{budget: %{usage_microunits: previous}} when is_integer(previous) ->
        command =
          reconciliation(snapshot, step_id, attempt_id, command_id)
          |> Map.merge(%{
            expected_usage_microunits: previous,
            usage_microunits: usage_microunits,
            receipt_ref: receipt_ref,
            reason: reason
          })

        :loom_protocol.validate(:correct_usage, command)

      _ ->
        {:error, %{schema_version: 1, code: :usage_not_settled}}
    end
  end

  @doc "Build an outcome inspection command for the exact reviewed attempt."
  def reconciliation(snapshot, step_id, attempt_id, command_id) do
    %{
      schema_version: 1,
      workflow_id: snapshot.workflow_id,
      expected_revision: snapshot.revision,
      command_id: command_id,
      step_id: step_id,
      attempt_id: attempt_id
    }
  end
end
