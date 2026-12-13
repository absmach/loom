# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom do
  @moduledoc """
  Elixir facade for Loom's native Control API and Events and Query API.

  Instances are host-supervised PIDs or OTP names. Context is a trusted host-built
  map with `schema_version`, `scope` and `actor`; it is never inferred from a
  workflow payload. Schema fields use fixed atoms and JSON objects use binary keys.
  All command methods retain explicit command IDs and expected revisions.
  """

  @type instance :: GenServer.server()
  @type context :: map()
  @type result :: {:ok, map()} | {:error, map()}

  defdelegate child_spec(options), to: Loom.Instance
  defdelegate start_link(options), to: Loom.Instance

  @doc """
  Deliver a named signal to a reviewed waiting step. Exact command replay is idempotent.
  With `wait_ms` (up to 60000) a signal that comes before its step waits is held until
  it does; `wait_key` names a journaled wait. A refusal carries `run_status`, `revision`
  and `step_status`: `signal_not_waiting` may change later, `wait_closed` will not.
  """
  def signal(instance, context, command),
    do: call(fn -> :loom_control.signal(instance, context, command) end)

  @doc """
  Update a run's metadata: `%{workflow_id:, updates: [%{op: "set", key: k, value: v} |
  %{op: "delete", key: k}]}` (1..32 updates, applied in order, atomically). Metadata
  is a small JSON object the run's steps and the application update while it runs
  (progress, phase, counters) and clients read in the run's projection (`metadata`).
  The last write wins; nothing is journaled. At most 64 keys of at most 128 bytes and
  64 KiB in all (`metadata_limit_reached`); a finished run refuses updates. Needs
  `signal` authority. Inside an embedded operation use `Loom.RunMetadata`.
  """
  def update_metadata(instance, context, command),
    do: call(fn -> :loom_run_metadata.update(instance, context, command) end)

  @doc """
  Send a message to a run's inbox: `%{workflow_id:, message_id:, value:}` with a
  JSON `value` of at most 64 KiB. Unlike a signal, the message is accepted whether
  or not the run waits for it; it queues until a journaled step receives it
  (`Loom.Journal.receive_message/3`), in send order, once. Needs `signal`
  authority. Returns `{:ok, %{sequence: n}}`; the same `message_id` with the same
  value returns the original sequence. A run takes at most 1,000 messages
  (`inbox_full`); a finished run refuses them (`workflow_not_active`).
  """
  def send_message(instance, context, command),
    do:
      call(fn ->
        :loom_inbox.send(instance, context, Map.put_new(command, :schema_version, 1))
      end)

  @doc """
  Message-with-start: send a message to the active run started under `key`, or start
  that run and queue the message for it. `command` has `key`, `message_id`, `value`
  and `submission` (a submission from `Loom.Workflow.submission/5`; its
  `command_id` is replaced). Returns `workflow_id`, `generation` (the key's run
  count), `started` and the message `sequence`. Concurrent calls for a key reach the
  same run; once it finishes, the next call starts generation + 1. Needs `submit`
  authority to start and `signal` authority to message.
  """
  @spec message_with_start(instance(), context(), map()) :: result()
  def message_with_start(instance, context, command),
    do:
      call(fn ->
        :loom_message_start.send(instance, context, Map.put_new(command, :schema_version, 1))
      end)

  @doc """
  Query a running step: the code of the remote attempt the run is executing answers
  `name` (registered with `ctx.onQuery` / `ctx.on_query` / `OnQuery`) with `args`,
  without changing the run. `options`: `timeout_ms` (100..30_000, default 5_000).
  Returns `%{result: value}`, or `:query_unavailable` when no step is running on a
  remote worker, `:unknown_query`, `:query_failed` or `:query_timeout`. Needs
  `request` authority. Nothing is recorded.
  """
  @spec query(instance(), context(), String.t(), String.t(), term(), keyword()) :: result()
  def query(instance, context, workflow_id, name, args \\ :null, options \\ []),
    do:
      call(fn ->
        :loom_run_query.ask(
          instance,
          context,
          Map.merge(
            %{schema_version: 1, workflow_id: workflow_id, name: name, args: args},
            Map.new(options)
          )
        )
      end)

  @doc "Discover authorized retained events across runs. Cursors expire when visible evidence changes; reads never dispatch work."
  def event_feed(instance, context, options \\ []),
    do:
      call(fn ->
        :loom_query.event_feed(
          instance,
          context,
          Map.merge(%{schema_version: 1, cursor: "", limit: 20}, Map.new(options))
        )
      end)

  @doc "Discover exact delayed-retry schedules across authorized runs, including their durable terminal outcomes."
  def scheduled_runs(instance, context, options \\ []),
    do:
      call(fn ->
        :loom_query.scheduled_runs(
          instance,
          context,
          Map.merge(%{schema_version: 1, cursor: "", limit: 20}, Map.new(options))
        )
      end)

  @doc "Create a scoped fixed-interval UTC schedule with an immutable workflow template."
  @spec create_schedule(instance(), context(), map()) :: result()
  def create_schedule(instance, context, command),
    do: call(fn -> :loom_control.create_schedule(instance, context, command) end)

  @doc """
  Create an event trigger in the caller's scope with `:manage_event_triggers`
  authority (build the command with `Loom.EventTrigger.create/5`). The caller
  becomes its owner: runs it starts execute as this actor under fresh authority.
  """
  @spec create_event_trigger(instance(), context(), map()) :: result()
  def create_event_trigger(instance, context, command),
    do: call(fn -> :loom_event_trigger.create(instance, context, command) end)

  @doc "Enable or disable an event trigger at its current revision."
  @spec set_event_trigger(instance(), context(), map()) :: result()
  def set_event_trigger(instance, context, command),
    do:
      call(fn ->
        :loom_event_trigger.set(instance, context, Map.put(command, :schema_version, 1))
      end)

  @doc "Read one event trigger with `:read_event_trigger` authority."
  @spec event_trigger(instance(), context(), String.t()) :: result()
  def event_trigger(instance, context, trigger_id),
    do:
      call(fn ->
        :loom_event_trigger.get(instance, context, %{schema_version: 1, trigger_id: trigger_id})
      end)

  @doc "List the scope's readable event triggers (at most 128 per scope)."
  @spec event_triggers(instance(), context()) :: result()
  def event_triggers(instance, context),
    do: call(fn -> :loom_event_trigger.list(instance, context, %{schema_version: 1}) end)

  @doc """
  Publish an event (`event_id`, `type`, JSON `payload` up to 64 KiB) with
  `:publish_event` authority. Every enabled trigger in the scope whose `event_type`
  equals `type` and whose filter matches the payload starts one run, with input
  `%{"event" => %{"id", "type", "payload"}, "trigger_id" => id, "params" => input}`.
  Publishing the same `event_id` again returns the same runs; at most 32 triggers
  may match. Returns `runs`, each with `trigger_id`, `status` (`:accepted` or
  `:rejected` with `reason`) and `workflow_id`; the IDs of the active runs it
  `resumed` and `cancelled`; and in `refused` each run that waited for it but could
  not take it, with `workflow_id` and `code` (for example `:output_limit_exceeded`).
  """
  @spec publish_event(instance(), context(), map()) :: result()
  def publish_event(instance, context, event),
    do:
      call(fn ->
        :loom_event_trigger.publish(instance, context, Map.put(event, :schema_version, 1))
      end)

  @doc "Pause/resume future automatic occurrences at an exact schedule revision."
  @spec set_schedule(instance(), context(), map()) :: result()
  def set_schedule(instance, context, command),
    do: call(fn -> :loom_control.set_schedule(instance, context, command) end)

  @doc "Request one idempotent manual occurrence, including while the schedule is paused."
  @spec trigger_schedule(instance(), context(), map()) :: result()
  def trigger_schedule(instance, context, command),
    do: call(fn -> :loom_control.trigger_schedule(instance, context, command) end)

  @doc """
  Run every slot of a schedule in `[start_at_unix_ms, end_before_unix_ms)`, a past
  range, as `backfill` occurrences (`Loom.Schedule.backfill/5` builds the command).
  At most 1,000 slots per command and 8 queued commands per schedule; works while
  the schedule is paused. Slots start oldest first: one at a time, each after the
  previous run finished, under any `overlap` but `:allow`, else up to 10 per pass. Each run
  reports its `schedule` slot (`scheduled_for_unix_ms`), and so do operation
  envelopes. The receipt has `slots`, `first_slot_unix_ms` and `last_slot_unix_ms`;
  errors are `backfill_in_future`, `backfill_too_large`, `backfill_empty` and
  `backfill_queue_full`. Requires `:manage_schedules`.
  """
  @spec backfill_schedule(instance(), context(), map()) :: result()
  def backfill_schedule(instance, context, command),
    do: call(fn -> :loom_control.backfill_schedule(instance, context, command) end)

  @doc "Read a schedule; never advances its cursor or triggers a workflow."
  @spec schedule(instance(), context(), binary()) :: result()
  def schedule(instance, context, schedule_id),
    do:
      call(fn ->
        :loom_query.schedule(instance, context, %{schema_version: 1, schedule_id: schedule_id})
      end)

  @doc "List currently authorized schedules in the exact context scope."
  @spec schedules(instance(), context(), keyword()) :: result()
  def schedules(instance, context, options \\ []),
    do:
      call(fn ->
        :loom_query.schedules(
          instance,
          context,
          Map.merge(%{schema_version: 1, after_id: "", limit: 50}, Map.new(options))
        )
      end)

  @doc "Page durable occurrences; workflow links additionally require current workflow read permission."
  @spec schedule_history(instance(), context(), binary(), keyword()) :: result()
  def schedule_history(instance, context, schedule_id, options \\ []),
    do:
      call(fn ->
        :loom_query.schedule_history(
          instance,
          context,
          Map.merge(
            %{schema_version: 1, schedule_id: schedule_id, after_sequence: 0, limit: 50},
            Map.new(options)
          )
        )
      end)

  @doc "Read this actor's scoped administration receipt without triggering work."
  @spec schedule_result(instance(), context(), binary()) :: result()
  def schedule_result(instance, context, command_id),
    do:
      call(fn ->
        :loom_query.schedule_result(instance, context, %{
          schema_version: 1,
          command_id: command_id
        })
      end)

  @doc "Read the instance-wide local worker limit and revision with current :observe_capacity authority."
  @spec capacity(instance(), context()) :: result()
  def capacity(instance, context),
    do: call(fn -> :loom_query.capacity(instance, context, %{schema_version: 1}) end)

  @doc """
  Change the shared local worker ceiling with :manage_capacity authority.
  Zero pauses new starts; active work drains without cancellation. The exact
  revision, nonblank reason and command ID are required. Changes and receipts
  survive PostgreSQL restart; replay returns the original receipt without restoring
  its limit. All scopes in this instance share the ceiling. Outstanding-operation
  reservations and remote executor capacity are separate and unchanged.
  """
  @spec set_capacity(instance(), context(), map()) :: result()
  def set_capacity(instance, context, command),
    do: call(fn -> :loom_control.set_capacity(instance, context, command) end)

  @doc "Read the current actor's capacity command receipt in this scope; never changes capacity."
  @spec capacity_result(instance(), context(), binary()) :: result()
  def capacity_result(instance, context, command_id),
    do:
      call(fn ->
        :loom_query.capacity_result(instance, context, %{
          schema_version: 1,
          command_id: command_id
        })
      end)

  @doc """
  Send a request to a journaled step waiting in code with `Loom.Journal.wait/4`
  and wait for its answer (`Loom.Journal.respond/3`). The request has `request_id`,
  `workflow_id`, `step_id`, `name` (the wait's signal name), JSON `value` and
  `timeout_ms` (1..60_000). Returns `{:ok, %{response: value}}`. Needs `:request`
  and `:signal` authority. A request to a step that is not waiting for `name` yet
  (busy, sleeping, waiting for something else) is queued, in order, up to 32 per
  step (`request_queue_full`), and delivered at its next wait for `name`; a step or
  run that finishes first returns `request_not_accepted`. A passed timeout returns
  `request_timeout` but the request stays delivered or queued. Retrying the same
  `request_id` returns the same response.
  """
  @spec send_request(instance(), context(), map()) :: result()
  def send_request(instance, context, request),
    do:
      call(fn ->
        :loom_request.request(instance, context, Map.put(request, :schema_version, 1))
      end)

  @doc """
  Read a run's output stream after sequence `:after` (default 0), with current
  `:read` authority. Options: `:limit` (1..500, default 100) and `:wait_ms`
  (0..25_000): with a wait, an empty page waits for new entries until the run
  finishes. Returns `entries` (each with `sequence`, `channel`, `data`, `step_id`,
  `attempt_id`, `at_unix_ms`), `next_after` to pass as the next `:after`,
  `workflow_status` and `complete` (the run finished and every entry was read).
  The final result is the run's own output, not the stream.
  """
  @spec stream(instance(), context(), String.t(), keyword()) :: result()
  def stream(instance, context, workflow_id, options \\ []) do
    query = Map.merge(%{workflow_id: workflow_id}, Map.new(options))
    call(fn -> :loom_stream.read(instance, context, query) end)
  end

  @doc """
  Read one step's journal (agent step contract) with current `:read` authority:
  each entry's key, kind, effect, status, owning attempt and generation, times,
  recorded result, receipt and how often later attempts reused it.
  """
  @spec journal(instance(), context(), String.t(), String.t()) :: result()
  def journal(instance, context, workflow_id, step_id),
    do:
      call(fn ->
        :loom_journal.list(instance, context, %{workflow_id: workflow_id, step_id: step_id})
      end)

  @doc """
  A recorded step's envelope (the input its code saw) and status, for replay
  checking. See `Loom.Testing.replay/6`; SDKs replay remote handlers with it.
  """
  @spec replay_step(instance(), context(), String.t(), String.t()) :: result()
  def replay_step(instance, context, workflow_id, step_id),
    do: call(fn -> :loom_replay.bundle(instance, context, workflow_id, step_id) end)

  @doc """
  Answer one journal request of code being replayed against a recorded step:
  `%{request: begin, requested: keys}` (the recorded result, or a stop at a
  divergence or where the recording ends) or `%{done: true, requested: keys}`
  (recorded calls the code never asked for). Writes nothing.
  """
  @spec replay_check(instance(), context(), String.t(), String.t(), map()) :: result()
  def replay_check(instance, context, workflow_id, step_id, check),
    do: call(fn -> :loom_replay.check(instance, context, workflow_id, step_id, check) end)

  @doc """
  Read whether new runs of one definition `name` are paused in the caller's scope,
  with `:observe_definition_pause` authority. An unpaused name reports revision 0.
  """
  @spec definition_pause(instance(), context(), String.t()) :: result()
  def definition_pause(instance, context, name),
    do:
      call(fn ->
        :loom_definition_pause.get(instance, context, %{schema_version: 1, name: name})
      end)

  @doc """
  Pause or resume new runs of one definition name in the caller's scope, with
  `:manage_definition_pause` authority. The command has `command_id`, `name`,
  `expected_revision` (from `definition_pause/3`), boolean `paused` and a nonempty
  `reason`; replay returns the original receipt. Optional policy fields persist
  until changed:

    * `mode: :hold` (default) stores new top-level submissions and scheduled
      occurrences as `:held` runs in a FIFO backlog; `:reject` returns
      `definition_paused` instead.
    * `max_held` (1..10_000, default 1_000): a full backlog returns `definition_hold_full`.
    * `release_per_second` (1..1_000, default 10): after resume, held runs start in
      arrival order at this rate through normal admission; new submissions join the
      tail until the backlog drains.
    * `max_hold_ms` (1_000..31_536_000_000, a year): held runs older than this are cancelled
      with `hold_expired` instead of starting on stale input.

  A released run's deadline starts when it is released. Held runs can be cancelled
  and appear in `list/3` with status `:held`. Admitted runs, and children of running
  parents, are never held.
  """
  @spec set_definition_pause(instance(), context(), map()) :: result()
  def set_definition_pause(instance, context, command),
    do:
      call(fn ->
        :loom_definition_pause.set(instance, context, Map.put(command, :schema_version, 1))
      end)

  @doc """
  Read the caller's scope worker build setting with `:observe_worker_build`
  authority: the `current` build new runs are pinned to (nil when unset), its
  `revision`, a running `ramp` with its counts (`completed`, `failed`), and the
  last automatic rollback (`rolled_back`). See `set_worker_build/3`.
  """
  @spec worker_build(instance(), context()) :: result()
  def worker_build(instance, context),
    do: call(fn -> :loom_worker_build.get(instance, context, %{schema_version: 1}) end)

  @doc """
  Set the scope's current worker build with `:manage_worker_build` authority. The
  command has `command_id`, `expected_revision` (from `worker_build/2`), `current`
  (a build ID, or nil to stop pinning) and a nonempty `reason`.

  Remote workers report a `build_id` with discovery and claims. A run submitted
  while a build is current is pinned to it, with its children: each of its remote
  attempts is claimable only by workers of that build, so deploying new code never
  moves a running or paused run. Runs with no pin, and definitions with
  `versioning: :auto_upgrade`, follow the current build attempt by attempt. List
  runs with `worker_build:` to see what an old build still has to finish.

  An optional `ramp: %{build: id, percent: 1..99, rollback: %{min_runs:,
  max_failure_percent:}}` rolls a build out gradually: that percent of new pinned
  runs pins to `build` (chosen by the submission's command ID, so a retry lands
  on the same build). With `rollback`, once `min_runs` ramped runs that one of
  its workers ran have finished and at least `max_failure_percent` of them
  failed, Loom ends the ramp itself, bumps the revision and records
  `rolled_back` (and a `:build_rolled_back` notification when configured).
  `ramp: nil` ends it; a command without `ramp` keeps it, and making its build
  `current` promotes it (`ramp_is_current` if a ramp names the current build).
  """
  @spec set_worker_build(instance(), context(), map()) :: result()
  def set_worker_build(instance, context, command),
    do:
      call(fn ->
        :loom_worker_build.set(instance, context, Map.put(command, :schema_version, 1))
      end)

  @doc "Read the creating actor's worker build change receipt."
  @spec worker_build_result(instance(), context(), binary()) :: result()
  def worker_build_result(instance, context, command_id),
    do:
      call(fn ->
        :loom_worker_build.result(instance, context, %{schema_version: 1, command_id: command_id})
      end)

  @doc "Read the persisted instance budget setting with :observe_budget permission."
  @spec budget(instance(), context()) :: result()
  def budget(instance, context),
    do: call(fn -> :loom_query.budget(instance, context, %{schema_version: 1}) end)

  @doc """
  Set the cumulative instance budget with :manage_budget permission. Bind the current
  revision and a reason with Loom.Budget.change/4. nil in that builder disables new
  budget checks; it does not erase recorded charges or unresolved reservations.
  Zero allows only zero-reservation work when existing charges/reservations are zero.
  """
  @spec set_budget(instance(), context(), map()) :: result()
  def set_budget(instance, context, command),
    do: call(fn -> :loom_control.set_budget(instance, context, command) end)

  @doc "Read the creating actor's scoped budget receipt; never reapplies the setting."
  @spec budget_result(instance(), context(), binary()) :: result()
  def budget_result(instance, context, command_id),
    do:
      call(fn ->
        :loom_query.budget_result(instance, context, %{
          schema_version: 1,
          command_id: command_id
        })
      end)

  @doc "Read the durable outstanding-operation ceiling and revision. `:null` means unlimited."
  @spec outstanding_capacity(instance(), context()) :: result()
  def outstanding_capacity(instance, context),
    do: call(fn -> :loom_query.outstanding_capacity(instance, context, %{schema_version: 1}) end)

  @doc """
  Change the shared operation admission ceiling with :manage_outstanding_capacity.
  Requires an exact revision, command ID and reason. Zero closes new operation
  admissions; existing reservations and queued work remain intact. A larger limit
  does not retry denied work. `:null` is unlimited in the native command. Stored
  settings override boot defaults; old receipt replay never restores its limit.
  """
  @spec set_outstanding_capacity(instance(), context(), map()) :: result()
  def set_outstanding_capacity(instance, context, command),
    do: call(fn -> :loom_control.set_outstanding_capacity(instance, context, command) end)

  @doc "Read this actor's outstanding-capacity receipt in the current scope without changing admission."
  @spec outstanding_capacity_result(instance(), context(), binary()) :: result()
  def outstanding_capacity_result(instance, context, command_id),
    do:
      call(fn ->
        :loom_query.outstanding_capacity_result(instance, context, %{
          schema_version: 1,
          command_id: command_id
        })
      end)

  @doc """
  Submit a host-built workflow. Optional `session: %{namespace: ..., id: ...}`
  declares immutable conversation/request membership within this instance and
  exact scope. It additionally requires `:correlate_session` authorization of the
  full command, including on replay. Hosts must derive and validate this identity;
  never copy arbitrary model output or untrusted request fields into it. Membership
  grants no read/command authority and is not inherited by child or scheduled runs.

  The `command_id` makes the submission idempotent: the same command returns the
  same run, and a different command under it is `idempotency_conflict`. With
  `idempotency_window_ms` (1 s to 365 days) that holds only for the window after
  the run was created; afterwards the command ID starts a new run, with the same
  or another command, for example a per-user key that should run at most once an
  hour. The run reports `idempotency_expires_at_unix_ms`. A windowed command ID
  and the same command ID without a window are separate identities.

  `start_at_unix_ms` (an instant) or `delay_ms` (from submission, at most a year;
  not both) starts the run later: until then it is `held` and runs nothing, and
  it reports `start_at_unix_ms`. At that time it goes through admission as if
  submitted then: a paused definition holds it, flow control queues it by its
  key, otherwise it starts, with its deadline counted from that start. A `ttl_ms`
  counts from the start time. It can be cancelled while it waits, survives
  restarts, and a start time already past starts it now.
  """
  @spec submit(instance(), context(), map()) :: result()
  def submit(instance, context, command),
    do: call(fn -> :loom_control.submit(instance, context, command) end)

  @doc """
  Runs a recorded run's definition again as a new run, for example after fixing a
  bug: `%{schema_version: 1, command_id: id, workflow_id: original}` with optional
  `input` (default: the original input) and `host_run_id`. Needs read access to the
  original and submit authority; priority, tags and session carry over, and the new
  run reports `replayed_from`. Returns `{:ok, %{workflow_id: new}}`.
  """
  def replay(instance, context, command),
    do: call(fn -> :loom_control.replay(instance, context, command) end)

  @doc """
  Runs a finished run again from one step, for example after fixing that step's
  worker: `%{schema_version: 1, command_id: id, workflow_id: original, step_id: step}`
  with optional `host_run_id` and `journal` (`:reuse`, the default, or `:fresh`).
  The new run runs the step and every step after it
  again; every other step that completed or was skipped keeps its recorded result
  and is not executed. With `journal: :reuse`, a journaled step that runs again
  returns the original's recorded result for each call made with the same key and
  input; a call whose input changed runs fresh. A gate after which a step runs again asks for a new
  decision. If a step that would run again outside that part has an uncertain
  effect, the rewind is refused with `rewind_repeats_uncertain_effect` and the
  `steps`; rewind from such a step to repeat it deliberately.

  `step_inputs` corrects what steps were given: a list of up to 32
  `%{step_id: id, input: json}` for operation, service, child or map steps
  (`step_input_not_supported` for others, `unknown_step` for a step not in the
  definition), replacing that step's `input` in the new run's definition. Each
  corrected step runs again, with every step after it, even outside the part
  `step_id` starts; with `journal: :reuse` its recorded calls whose input is
  unchanged are still reused. The new run's `rewound_from` names them in
  `corrected_inputs`. A different correction under the same command ID
  conflicts.

      Loom.rewind(i, ctx, %{schema_version: 1, command_id: "fix-1", workflow_id: run,
        step_id: "search", step_inputs: [%{step_id: "search", input: %{"query" => "fixed"}}]})

  The original must be completed, failed, rejected or cancelled
  (`run_not_finished`), unless `allow_active: true` forks a run that is still
  active (see `fork/3`), and `step_id` one of its definition's steps
  (`unknown_step`). Same authority as `replay/3`. The new run reports
  `rewound_from` (`%{workflow_id, step_id}`), its reused steps carry
  `reused: true`, and it uses the current worker build. Returns
  `{:ok, %{workflow_id: new, reused_steps: [...], rerun_steps: [...]}}`.
  """
  def rewind(instance, context, command),
    do: call(fn -> :loom_control.rewind(instance, context, command) end)

  @doc """
  Forks a run, active or finished, from `step_id`: `rewind/3` with
  `allow_active: true`. The new run reuses the steps outside the forked part and
  runs the rest, for example with other `step_inputs`, while the original goes on
  unchanged. A step that is running outside the forked part refuses the fork
  (`step_still_running`); a suspended or cancelling run cannot fork
  (`run_not_finished`). Recorded calls are copied as they were when the fork was
  made (`rewound_from.forked_at_unix_ms`).
  """
  def fork(instance, context, command),
    do: rewind(instance, context, Map.put(command, :allow_active, true))

  @doc """
  Completes a waitpoint token created by a journaled step
  (`Loom.Journal.create_waitpoint/3`), delivering `value` as that step's signal.
  Possession of the token is the authority, so the token must stay secret. A
  token completes at most once: a later call returns `idempotency_conflict` or the
  original receipt. Returns `signal_not_waiting` if the step is not waiting yet, unless
  `options` gives `wait_ms:` (up to 60000): then it is held until the step waits.
  """
  def complete_waitpoint(instance, token, value, options \\ []),
    do: call(fn -> :loom_waitpoint.complete(instance, token, value, Map.new(options)) end)

  @doc """
  Submits 1..100 workflows in one call. Each submission is handled exactly as by
  `submit/3`, in list order, with its own command ID, authorization, idempotency and
  flow control, so one rejected item does not affect the others. Returns
  `{:ok, %{runs: [%{command_id:, status: :accepted, workflow_id:} |
  %{command_id:, status: :rejected, error: %{code: ...}}]}}` in the same order.
  """
  @spec submit_many(instance(), context(), [map()]) :: result()
  def submit_many(instance, context, submissions)
      when is_list(submissions) and length(submissions) in 1..100 do
    runs =
      Enum.map(submissions, fn submission ->
        command_id = if is_map(submission), do: Map.get(submission, :command_id), else: nil

        case submit(instance, context, submission) do
          {:ok, %{workflow_id: id}} ->
            %{command_id: command_id, status: :accepted, workflow_id: id}

          {:error, error} ->
            %{command_id: command_id, status: :rejected, error: Map.take(error, [:code, :reason])}
        end
      end)

    {:ok, %{schema_version: 1, runs: runs}}
  end

  def submit_many(_, _, _), do: {:error, %{code: :invalid_request}}

  @doc """
  Submits an independent child run with an immutable host-declared parent.

  `parent` requires `:workflow_id`, `:step_id`, `:attempt_id`, and optionally a
  retained `:span_id`. The parent must be a running attempt in the same instance
  and scope, and the caller must be allowed to read it and submit the child.
  Link and child creation commit together. A retry uses a new command ID and its
  own attempt reference. Up to 64 children per attempt are retained; no implicit
  waiting, cancellation propagation or accounting aggregation is introduced.
  """
  def submit_child(instance, context, command, parent) when is_map(command),
    do: submit(instance, context, Map.put(command, :parent_run, parent))

  @spec decide_gate(instance(), context(), map()) :: result()
  def decide_gate(instance, context, command),
    do: call(fn -> :loom_control.decide_gate(instance, context, command) end)

  @doc """
  Pause one active run: `%{schema_version: 1, command_id:, workflow_id:, reason:}`
  (optionally `expected_revision:`).

  No new attempt starts while it is paused, and a running journaled step stops at
  its next call: the call does not run, the attempt ends and frees its worker,
  and the step waits. What already completed is kept. The run reports status
  `:paused` and its `pause` (`reason`, `actor_id`, `paused_at_unix_ms`). Steps
  that are not journaled finish their current attempt. Cancelling a paused run
  works as usual. Refused with `:run_paused` if it is already paused. Policy
  action `:pause`.
  """
  @spec pause(instance(), context(), map()) :: result()
  def pause(instance, context, command),
    do: call(fn -> :loom_control.pause(instance, context, command) end)

  @doc """
  Unpause a run paused with `pause/3` (same command shape). Steps that stopped
  at a call resume on a new attempt that reuses their recorded calls, and held
  steps start. Refused with `:run_not_paused` otherwise. Policy action `:unpause`.
  """
  @spec unpause(instance(), context(), map()) :: result()
  def unpause(instance, context, command),
    do: call(fn -> :loom_control.unpause(instance, context, command) end)

  @doc """
  Answers a question a journaled step asked (`Loom.Journal.ask/4`):
  `%{command_id:, workflow_id:, step_id:, answer:}` (optional `key:` when the
  step asked more than once, and `expected_revision:`). The answer must satisfy
  the question's `answer_schema` (`answer_schema_mismatch`) and fit the
  definition's `max_output_bytes`; the step resumes with it. Refused with
  `question_not_waiting` when the step has no open question (or another key),
  `wait_expired` after its timeout. The run's events record who answered.
  Policy action `answer`. The same command ID returns the same receipt.
  """
  @spec answer(instance(), context(), map()) :: result()
  def answer(instance, context, command),
    do:
      call(fn ->
        :loom_control.answer(instance, context, Map.put_new(command, :schema_version, 1))
      end)

  @doc """
  Completes or skips a stuck step, for an operator: a step that waits with no
  attempt running (a signal wait, a sleep, a join, or a journaled step that
  yielded at one of them) in an active or paused run.

      Loom.resolve_step(i, ctx, %{schema_version: 1, command_id: "unstick-1",
        workflow_id: run, step_id: "approval", outcome: :completed,
        output: %{"approved" => true}, reason: "approved by phone"})

  `outcome: :completed` records `output` (JSON, within the definition's
  `max_output_bytes`) as the step's output; `:skipped` settles it with a null
  output, as a `run_if` skip does. Its dependents then proceed. The step reports
  `resolved` (`outcome`, `actor_id`, `reason`, `at_unix_ms`) in its history and
  the run's events record `workflow_step_resolved`. `expected_revision` is
  optional. Refused with `step_not_resolvable` for a step that is running,
  not yet ready, waiting for a gate decision or a child run, or finished;
  `unknown_step` for a step not in the run. Policy action `resolve_step`.

  In a **suspended** run, it also settles a step whose latest attempt is
  `uncertain` and that nothing could settle: a remote worker gone for good after
  starting, an effect neither the worker nor the operation's `inspect/2` can see.
  The operator states the outcome, `:completed` (with `output`) or `:failed`.
  It is recorded as an inspection's definite result would be (the attempt's
  receipt is `loom:resolved:<command_id>`), so the run can then be resumed,
  retried or cancelled, and `workflow_step_resolved` records who stated it and
  why. `:failed` is accepted only there.

  After the run **ended** (completed, failed, cancelled or rejected), an
  `uncertain` attempt of the step still holds its outstanding-operation slot:
  resolving the step states the outcome (`:completed` or `:failed`) of its latest
  uncertain attempt alone, which releases the slot. The run and its steps stay
  as they ended.
  """
  @spec resolve_step(instance(), context(), map()) :: result()
  def resolve_step(instance, context, command),
    do:
      call(fn ->
        :loom_control.resolve_step(instance, context, Map.put_new(command, :schema_version, 1))
      end)

  @doc """
  Scores a run of the caller's scope from outside it, in any status, for
  evaluators and people (`:score_run`): how good its result was.

      Loom.score_run(i, ctx, %{workflow_id: run, score_id: "eval-1", name: "helpfulness",
        value: 0.8, comment: "answered, but long"})

  `value` is a number; `score_id` deduplicates (the same content returns the same
  score, other content `idempotency_conflict`). A run keeps at most 64 scores
  (`score_limit_reached`), listed as its `scores`. Each also counts in
  `score_summary/3` and, for a run of a worker build ramp whose rollback rule
  judges this score's name, in that ramp. Journaled code scores its own run with
  `Loom.Journal.score/5`.
  """
  @spec score_run(instance(), context(), map()) :: result()
  def score_run(instance, context, command),
    do:
      call(fn ->
        :loom_score.score_run(instance, context, Map.put_new(command, :schema_version, 1))
      end)

  @doc """
  Average scores of the caller's scope (`:observe_scores`), one row per workflow,
  worker build and score name: `count`, `average`, `min`, `max`, `last_at_unix_ms`.
  `opts` narrows them: `workflow:`, `worker_build:`, `name:`.
  """
  @spec score_summary(instance(), context(), keyword()) :: result()
  def score_summary(instance, context, opts \\ []),
    do:
      call(fn ->
        :loom_score.summary(
          instance,
          context,
          Map.merge(
            %{schema_version: 1},
            Map.new(Keyword.take(opts, [:workflow, :worker_build, :name]))
          )
        )
      end)

  @doc """
  Replaces a live run's breakpoints, for an operator debugging it: the run
  pauses by itself when it reaches one (see `Loom.Workflow.submission/5`'s
  `breakpoints:` to set them from the start).

      Loom.set_breakpoints(i, ctx, %{command_id: "bp-1", workflow_id: run,
        breakpoints: [%{step_id: "publish"}, %{step_id: "agent", key_prefix: "tool/refund/"}]})

  `%{step_id: s}` pauses before operation step `s` starts; with `key_prefix:`, when
  journaled code in step `s` begins a call or spawn whose key starts with it. A hit
  pauses the run (`pause.breakpoint` names it, event `workflow_breakpoint_hit`)
  and uses the breakpoint up; `unpause/3` goes on. At most 16; `[]` clears them;
  a step not in the run is `unknown_step`. `expected_revision` is optional.
  Policy action `set_breakpoints`.
  """
  @spec set_breakpoints(instance(), context(), map()) :: result()
  def set_breakpoints(instance, context, command),
    do:
      call(fn ->
        :loom_control.set_breakpoints(instance, context, Map.put_new(command, :schema_version, 1))
      end)

  @doc """
  Moves the timer of a step that sleeps or waits, for an operator: wake a sleep
  now or later, or give a wait more (or less) time before its timeout. Covers
  sleep and wait steps and journaled steps that yielded at a sleep, wait,
  question, receive, event wait, rate limit, circuit breaker or retry backoff.

      Loom.reschedule_timer(i, ctx, %{schema_version: 1, command_id: "wake-1",
        workflow_id: run, step_id: "cool-down", delay_ms: 0, reason: "skip the wait"})

  Give `wake_at_unix_ms` or `delay_ms` (from now; 0 fires now). The time is
  clamped to between now and the run's deadline, and the reply's
  `deadline_unix_ms` is the time set. When it comes, the step does what it
  would have done at its own time: a sleep wakes, a wait times out. The step's
  history records `rescheduled` (deadline, previous, actor, reason) and the run's
  events `workflow_timer_rescheduled`. `expected_revision` is optional; refused
  with `step_not_waiting` for a step without a running timer. Policy action
  `reschedule_timer`.
  """
  @spec reschedule_timer(instance(), context(), map()) :: result()
  def reschedule_timer(instance, context, command),
    do:
      call(fn ->
        :loom_control.reschedule_timer(
          instance,
          context,
          Map.put_new(command, :schema_version, 1)
        )
      end)

  @spec cancel(instance(), context(), map()) :: result()
  def cancel(instance, context, command),
    do: call(fn -> :loom_control.cancel(instance, context, command) end)

  @doc """
  Request cancellation for 1..20 exact reviewed workflow revisions. The command ID
  binds the complete target set and reason to the current scope and actor ID.
  Results are per item; `:accepted` means cancellation was requested, not that an
  external effect stopped. `:complete` means all items have definitive receipts or
  rejections, not that all workflows finished. Results without current workflow
  read permission are `:withheld`.

  A `:pending` batch needs an explicit identical resubmission to continue. No
  background worker resumes it after disconnect/restart. Timeouts may have committed
  an item; preserve the command ID and payload when retrying. Changed targets,
  revisions or reason conflict; target order is ignored. Requires `:bulk_cancel`
  plus the existing per-workflow `:cancel` authority for each dispatched item.
  """
  @spec bulk_cancel(instance(), context(), map()) :: result()
  def bulk_cancel(instance, context, command),
    do: call(fn -> :loom_control.bulk_cancel(instance, context, command) end)

  @doc """
  Retry 1..20 exact reviewed workflow revisions and step/attempt identities.
  Requires `:bulk_retry` and normal per-item `:retry` authorization, verified
  retry-safe evidence and existing workflow limits. The reason is retained in
  the batch audit; it does not change the single-attempt retry command.

  Shares bulk cancellation's immutable command identity, partial outcomes and
  explicit continuation semantics. `:accepted` means retry admission committed,
  not that an operation dispatched or succeeded. Reads never dispatch work.
  """
  @spec bulk_retry(instance(), context(), map()) :: result()
  def bulk_retry(instance, context, command),
    do: call(fn -> :loom_control.bulk_retry(instance, context, command) end)

  @doc """
  Recovers from a bad deployment: rewinds the finished runs that a bad worker
  build ran steps of, so they run again on the current build.

      Loom.recover_build(i, ctx, %{schema_version: 1, command_id: "undo-v42",
        bad_build: "v42", reason: "v42 corrupts invoices"})

  Without `workflow_ids` (at most 100), the targets are the runs a worker of
  `bad_build` claimed an attempt of, in `statuses` (default `[:failed]`; also
  `:completed`, `:cancelled`, `:rejected`), newest first, at most `limit`
  (default 50). They are fixed when the command is first accepted. Each target
  is rewound (`rewind/3`) from the first step that build touched, and every other
  step it touched runs again too, with what depends on them; other steps keep
  their results. A child run is recovered through its top run, whose step starts
  it again. `journal` is `:fresh` by default, so nothing the bad build recorded is
  reused (`:reuse` keeps matching calls).

  A run is recovered from a build once, so when more runs need it than `limit`,
  send further commands (each with its own `command_id`) until one returns no
  rows. Named runs that cannot be recovered are reported rejected
  (`run_not_finished`, `status_not_selected`, `no_attempt_on_build`,
  `already_recovered` with `recovered_as`, `recover_parent_run` with
  `parent_workflow_id`).

  Refused with `bad_build_is_current` while `bad_build` is still the scope's
  current build, `bad_build_is_ramping` while a ramp still sends runs to it, and
  `current_build_required` while no build is current: set the good one first
  (`set_worker_build/3`). Returns the
  batch view of `bulk_result/3` (operation `:recover_build`); an accepted row's
  receipt names the new run. A batch that ran out of time is continued by
  calling again with the same command. Requires `:recover_build`, and the
  rewind authority for each run.
  """
  @spec recover_build(instance(), context(), map()) :: result()
  def recover_build(instance, context, command),
    do: call(fn -> :loom_control.recover_build(instance, context, command) end)

  @doc """
  Acts on the runs a search selects: cancel, pause, unpause, resume, retry,
  rewind or message every match, in bounded batches.

      Loom.bulk_select(i, ctx, %{schema_version: 1, command_id: "stop-old-agents",
        operation: :cancel, reason: "superseded prompt",
        selection: %{name: "research-agent", created_before_unix_ms: cutoff,
          created_from_unix_ms: 0}})

  `selection` takes the `list/3` filters: `status`, `name` (exact definition
  name), `tag`, `search`, `where` (search conditions on metadata or input),
  `worker_build`, `created_from_unix_ms` with `created_before_unix_ms`, and
  `scan_limit`; at least one of them (`empty_selection`). The first `limit`
  (default 100, at most 1000) matching runs, newest first, whose status the
  operation applies to are fixed as the batch's targets when the command is
  first accepted; runs that match later are not added. Run it again under a new
  command ID for the next batch.

  The statuses each operation applies to: `:cancel` running, waiting for
  approval, paused, suspended or held runs; `:pause` running or waiting for
  approval; `:unpause` paused; `:resume` and `:retry` suspended (retry takes
  the run's retry-safe attempt, as the `continuation` projection of `get/3`
  names it); `:rewind` finished runs, from `step_id`, or else from each run's
  first step in definition order that did not complete (`no_unfinished_step`
  when every step completed), with an optional `journal`; `:message` sends
  `value` to the inbox of running, waiting or paused runs (`value_required`).
  `step_id` and `journal` are for rewind only, `value` for message only
  (`option_not_allowed`).

  Each item is the ordinary single-run command, with the run's current
  revision, and its own authority; a refusal is that item's result (for
  example `workflow_not_active` for a run that finished meanwhile). Returns the
  batch view of `bulk_result/3`, with the `operation`, `selection` and `limit`.
  A `:pending` batch that ran out of time is continued by calling again with
  the same command. Requires `:bulk_select`. Preview first with `bulk_preview/3`.
  """
  @spec bulk_select(instance(), context(), map()) :: result()
  def bulk_select(instance, context, command),
    do:
      call(fn ->
        :loom_control.bulk_select(instance, context, Map.put_new(command, :schema_version, 1))
      end)

  @doc """
  What `bulk_select/3` with this `operation`, `selection` and `limit` would
  act on now, without acting: `matched` (runs the selection matches, with
  `by_status`), `eligible` (those whose status the operation applies to),
  `selected` (how many a batch would take) and `sample` (the first 20 of
  them, newest first: `workflow_id`, `name`, `status`, `created_at_unix_ms`,
  `tags`). Needs `:list` authority, and `:read` for each run counted.
  """
  @spec bulk_preview(instance(), context(), map()) :: result()
  def bulk_preview(instance, context, query),
    do:
      call(fn ->
        :loom_query.bulk_preview(instance, context, Map.put_new(query, :schema_version, 1))
      end)

  @doc "Read the current actor's durable batch outcomes with `:read_bulk`; never dispatches work."
  @spec bulk_result(instance(), context(), binary()) :: result()
  def bulk_result(instance, context, command_id),
    do:
      call(fn ->
        :loom_query.bulk_result(instance, context, %{schema_version: 1, command_id: command_id})
      end)

  @doc """
  Read the instance's shared rate limiters (`rate_limits:` instance option) and
  their busiest buckets: for each limiter `name`, `limit`, `period_ms`,
  `partition`, `max_keys`, `active_keys` (buckets below full) and up to 100
  `buckets` with `key`, `available` units and `full_in_ms`. Buckets of a
  `:tenant`-partitioned limiter are listed only for the caller's own scope.
  Requires `:observe_rate_limits`.
  """
  @spec rate_limits(instance(), context()) :: result()
  def rate_limits(instance, context),
    do: call(fn -> :loom_rate_limit.list(instance, context) end)

  @doc """
  Add, change or remove one shared rate limiter at runtime with
  `:manage_rate_limits` authority. The command has `command_id`,
  `expected_revision` (the `revision` from `rate_limits/2`, instance-wide),
  `limiter`, a nonblank `reason`, and either `limit` and `period_ms` (optional
  `partition`, `max_keys`) or `remove: true`. Once a change is stored, the stored
  set replaces the `rate_limits:` startup option. A changed limiter keeps each
  bucket's available units, capped at the new limit; a removed one drops its
  buckets, and steps that still name it fail at dispatch. An exact replay returns
  the original receipt (`limiter`, `previous`, `current`, `revision`).
  """
  @spec set_rate_limit(instance(), context(), map()) :: result()
  def set_rate_limit(instance, context, command),
    do:
      call(fn ->
        :loom_rate_limit.set(instance, context, Map.put_new(command, :schema_version, 1))
      end)

  @doc """
  Drop every cross-run cache entry of the caller's scope in `namespace` with
  `:manage_step_cache`: `"call:<operation>@<version>"` (or `"call:<name>"`) for
  journaled calls, `"step:<operation>@<version>"` (plus `"/<name>"`) for steps.
  Returns `%{namespace, cleared}`; later runs record afresh.
  """
  @spec clear_step_cache(instance(), context(), binary()) :: result()
  def clear_step_cache(instance, context, namespace),
    do: call(fn -> :loom_step_cache.clear(instance, context, %{namespace: namespace}) end)

  @doc """
  Read one key of the caller's scope's durable memory (`:read_memory`): keyed
  JSON state that outlives runs, which journaled code reads and writes with
  `Loom.Journal.get_memory/4` and friends. Returns `%{store, key, value, revision,
  updated_at_unix_ms, updated_by}`; an absent key has `revision: 0` and `value: :null`.
  """
  @spec get_memory(instance(), context(), binary(), binary()) :: result()
  def get_memory(instance, context, store, key),
    do:
      call(fn ->
        :loom_memory.get(instance, context, %{schema_version: 1, store: store, key: key})
      end)

  @doc """
  Write one key of the caller's scope's durable memory (`:write_memory`).
  `expected_revision:` makes it conditional (0: the key must not exist); a
  mismatch is `stale_revision`. `ttl_ms:` (1 s to 10 years) lets the key expire:
  it then reads as absent and is swept; a write without it keeps the key. Returns
  `%{written: true, revision}`. Values are JSON of at most 64 KiB.
  """
  @spec put_memory(instance(), context(), binary(), binary(), term(), keyword()) :: result()
  def put_memory(instance, context, store, key, value, opts \\ []),
    do:
      call(fn ->
        :loom_memory.put(
          instance,
          context,
          memory_command(store, key, opts)
          |> Map.put(:value, if(is_nil(value), do: :null, else: value))
        )
      end)

  @doc """
  List keys of one store of the caller's scope's durable memory (`:read_memory`),
  with their values, in key order: `prefix:` keeps those starting with it,
  `after:` continues from a page's `next`, `limit:` (at most 100) caps the page,
  which also stops at about 1 MiB of values. Returns `%{entries, next}`; each
  entry has `key`, `value`, `revision`, `updated_at_unix_ms` and
  `expires_at_unix_ms`, and `next` is nil after the last page.
  """
  @spec list_memory(instance(), context(), binary(), keyword()) :: result()
  def list_memory(instance, context, store, opts \\ []),
    do:
      call(fn ->
        :loom_memory.list(
          instance,
          context,
          Map.merge(
            %{schema_version: 1, store: store},
            Map.new(Keyword.take(opts, [:prefix, :after, :limit]))
          )
        )
      end)

  @doc "Delete one key of the caller's scope's durable memory (`:write_memory`). Returns `%{deleted}`."
  @spec delete_memory(instance(), context(), binary(), binary(), keyword()) :: result()
  def delete_memory(instance, context, store, key, opts \\ []),
    do: call(fn -> :loom_memory.delete(instance, context, memory_command(store, key, opts)) end)

  defp memory_command(store, key, opts),
    do:
      Map.merge(
        %{schema_version: 1, store: store, key: key},
        Map.new(Keyword.take(opts, [:expected_revision, :ttl_ms]))
      )

  @doc "The creating actor's receipt for one `set_rate_limit/3` command (`:observe_rate_limits`)."
  @spec rate_limit_result(instance(), context(), binary()) :: result()
  def rate_limit_result(instance, context, command_id),
    do:
      call(fn ->
        :loom_rate_limit.result(instance, context, %{schema_version: 1, command_id: command_id})
      end)

  @doc """
  Read the instance's circuit breakers (`circuit_breakers:` instance option): for
  each `name`, the effective `state` (`:closed`, `:open` or `:half_open`), the
  `automatic_state` and `override` (`:auto`, `:open` or `:closed`),
  `recent_failures`, `probes_in_flight`, `opened_count`, `config`, and while not
  closed `opened_at_unix_ms` and `retry_at_unix_ms`. Requires
  `:observe_circuit_breakers`.
  """
  @spec circuit_breakers(instance(), context()) :: result()
  def circuit_breakers(instance, context),
    do: call(fn -> :loom_circuit_breaker.list(instance, context) end)

  @doc """
  Force one circuit breaker `:open` (every step and call that uses it waits: the
  dependency is paused everywhere) or `:closed` (everything goes through whatever
  fails), or return it to `:auto`, with `:manage_circuit_breakers` authority. The
  command has `command_id`, `circuit_breaker`, `state` and a nonblank `reason`.
  Returning a forced-open breaker to `:auto` lets one probe through before it
  closes. Waiting steps are asked again at once. An exact replay returns the
  original receipt (`previous`, `current`).
  """
  @spec set_circuit_breaker(instance(), context(), map()) :: result()
  def set_circuit_breaker(instance, context, command),
    do:
      call(fn ->
        :loom_circuit_breaker.set(instance, context, Map.put_new(command, :schema_version, 1))
      end)

  @doc "The creating actor's receipt for one `set_circuit_breaker/3` command (`:observe_circuit_breakers`)."
  @spec circuit_breaker_result(instance(), context(), binary()) :: result()
  def circuit_breaker_result(instance, context, command_id),
    do:
      call(fn ->
        :loom_circuit_breaker.result(instance, context, %{
          schema_version: 1,
          command_id: command_id
        })
      end)

  @doc "Correct a verified usage total with host-authorized evidence, retaining the original receipt."
  @spec correct_usage(instance(), context(), map()) :: result()
  def correct_usage(instance, context, command),
    do: call(fn -> :loom_control.correct_usage(instance, context, command) end)

  @doc "Schedule one verified retry for an absolute Unix millisecond time, with fresh checks when due."
  @spec schedule_retry(instance(), context(), map()) :: result()
  def schedule_retry(instance, context, command),
    do: call(fn -> :loom_control.schedule_retry(instance, context, command) end)

  @doc "Cancel a pending retry schedule; this does not cancel a dispatched operation."
  @spec cancel_retry(instance(), context(), map()) :: result()
  def cancel_retry(instance, context, command),
    do: call(fn -> :loom_control.cancel_retry(instance, context, command) end)

  @doc "Retry one exact attempt only after verified retry-safe evidence and fresh host authorization."
  @spec retry(instance(), context(), map()) :: result()
  def retry(instance, context, command),
    do: call(fn -> :loom_control.retry(instance, context, command) end)

  @doc "Explicitly continue never-dispatched work after verified completion."
  @spec resume(instance(), context(), map()) :: result()
  def resume(instance, context, command),
    do: call(fn -> :loom_control.resume(instance, context, command) end)

  @doc """
  Request cancellation of an uncertain external effect, in a suspended run or one
  that ended; acceptance is not proof it stopped.
  """
  @spec cancel_effect(instance(), context(), map()) :: result()
  def cancel_effect(instance, context, command),
    do: call(fn -> :loom_control.cancel_effect(instance, context, command) end)

  @doc """
  Inspect an uncertain outcome or missing usage for a settled attempt, without
  rerunning work. An uncertain attempt can be inspected while its run is
  suspended, and after the run ended: then a definite outcome (or one safe to
  repeat) settles the attempt alone and releases its outstanding-operation slot.
  """
  @spec reconcile(instance(), context(), map()) :: result()
  def reconcile(instance, context, command),
    do: call(fn -> :loom_control.reconcile(instance, context, command) end)

  @doc """
  Reads opt-in, instance-wide API counters and latency histograms since instance
  startup. Requires `:observe_telemetry` with `%{instance_id: id}` as resource.
  This permission covers all scopes; workflow read permission alone is insufficient.
  Enable with `telemetry: true`. Disabled, unavailable and counter-limit states
  contain no series. Validated API completions are counted, including errors and
  exact command replays; telemetry reads are excluded. Counters are ephemeral and
  reset on instance supervisor restart, independently of durable workflow history.
  """
  @spec telemetry(instance(), context()) :: result()
  def telemetry(instance, context),
    do: call(fn -> :loom_query.telemetry(instance, context, %{schema_version: 1}) end)

  @spec get(instance(), context(), binary()) :: result()
  def get(instance, context, workflow_id),
    do:
      call(fn ->
        :loom_query.get(instance, context, %{schema_version: 1, workflow_id: workflow_id})
      end)

  @doc """
  Lists readable workflows with totals for the entire matching creation cohort.
  Use `order: :created_desc` with `cursor: page.next_cursor` for newest-first
  pagination. Cursors bind the instance, scope, time range and filters; they do
  not grant authority. The default keeps the original `after_id` ordering.
  `name:` keeps only runs of exactly that definition name; `search:` matches
  text in the name, host run ID or workflow ID.
  `where:` takes up to 8 conditions (`%{path: ["metadata" | "input", ...], equals: v}`
  or another operator, see the conditions in `docs/execution-primitives.md`) that
  must all match the run's metadata or input; `aggregate/3` takes it too.
  `totals: false` reads only the page, newest first, so it takes the same time however
  many runs are kept; `aggregate` is then `:null`. With a filter that few runs match,
  a page ends early once `scan_limit` runs were read: it may be short or empty while
  `has_more` is true, and `next_cursor` goes on from there.
  `scan_limit` (1..200_000, default 10_000) bounds creation-range candidates before
  search/status/read filtering. Oversized cohorts return `:query_limit_exceeded`.
  `include_execution: true` adds operation step states and local worker counts
  across the readable matching cohort to `aggregate.execution`. This optional
  projection defaults to 10,000 steps (`execution_scan_limit` allows 1..200_000),
  and is capped at 256 operation/version pairs and 256 KiB,
  and has its own availability status.
  Local observations and durable reservation totals have separate timestamps.
  `aggregate.execution.outstanding_reservations` counts held, released and denied
  attempts using native admission rules. `attempt_scan_limit` (1..200_000, default
  10_000) bounds all stored attempts of the readable matching workflows; overflow
  gives that projection its own limit status without partial totals. Remote
  health remains unknown. Shared worker/outstanding ceilings are included only
  if host policy allows `:observe_capacity` for the instance.
  `include_usage: true` independently adds `aggregate.usage` for every stored
  attempt of matching readable workflows, including failures and superseded
  attempts. Effective verified microunits include corrections; unresolved reserves
  remain separate. `total_usage_microunits` is `:null` while any usage is unknown.
  `verified_usage_microunits` is `:null` without verified samples (verified zero
  remains zero). Coverage counts distinguish reserved, unaccounted, released and
  denied attempts. The attempt bound also applies to usage; overflow or sums
  exceeding JSON-safe integers produce a usage status without partial totals.
  Accounting has a separate read timestamp. Creation time selects workflows,
  not charge dates. No instance headroom, currency conversion or legacy costs
  are included; existing list/read authority controls access.

  With `include_contributors: true`, usage also includes `contributors`: a bounded
  page of exact workflow/step/attempt identities and budget projections from the
  same accounting observation. `contributor_limit` is 1..100 (default 25);
  `contributor_cursor` is opaque. Pages are bound to instance, full caller context,
  creation/search/status filters and the contribution snapshot. Corrections,
  settlement, new attempts or changed readable membership invalidate old pages:
  current totals remain visible and `contributors.status` becomes `:snapshot_changed`
  with no stale rows. Restart at an empty cursor. Scan/response bounds still apply;
  a changed candidate cohort during the read returns `usage.status: :cohort_changed`.
  """
  @spec list(instance(), context(), keyword()) :: result()
  def list(instance, context, options \\ []) do
    query = Map.merge(%{schema_version: 1, after_id: "", limit: 50}, Map.new(options))
    call(fn -> :loom_query.list(instance, context, query) end)
  end

  @doc """
  List host-declared sessions across all run dates in the exact current scope.
  Supply `session: %{namespace: ..., id: ...}` to read its runs in creation order.
  Uses current `:list` and per-run `:read` authority before grouping/counting.
  No cost, token or duration aggregates are inferred across related/child runs.

  Options: `:limit` (1–100, default 20), `:cursor` and `:scan_limit` (1–10,000).
  The scan covers the scope, including uncorrelated runs; exceeding it fails closed.
  Cursors bind instance, caller, session and retained revisions; changed evidence
  or visibility returns `:stale_cursor`. Restart from an empty cursor. A session
  without readable members returns `:not_found`, including after read revocation.
  `as_of_unix_ms` records observation freshness, not external conversation activity.
  """
  @spec sessions(instance(), context(), keyword()) :: result()
  def sessions(instance, context, options \\ []) do
    query = Map.merge(%{schema_version: 1, cursor: "", limit: 20}, Map.new(options))
    call(fn -> :loom_query.sessions(instance, context, query) end)
  end

  @doc """
  Counts all matching readable workflows in a half-open creation-time range.
  Requires `:created_from_unix_ms` (inclusive) and `:created_before_unix_ms`
  (exclusive); optional `:search` and `:status` match `list/3` filters.
  Uses current `:list` and per-workflow `:read` authority. Terminal duration
  reports known and unknown coverage. `list/3` also includes the aggregate for
  its entire filtered cohort, independently of its page cursor and limit.
  `:scan_limit` has the same meaning and bounds as in `list/3`; errors never return
  truncated totals.
  Supports `:include_execution` and `:include_usage` with the same contracts as `list/3`.
  """
  @spec aggregate(instance(), context(), keyword()) :: result()
  def aggregate(instance, context, options) do
    query = Map.merge(%{schema_version: 1}, Map.new(options))
    call(fn -> :loom_query.aggregate(instance, context, query) end)
  end

  @doc """
  Lists unresolved approval, outcome, recovery and cleanup issues across all run
  creation dates. Requires list and per-workflow read authority. Counts cover only
  readable issues. Optional `:kind`, `:cursor`, `:limit` (default 20), `:scan_limit`
  and `:attempt_scan_limit` (each 1..10_000) bound discovery of nonterminal runs and
  their attempts; exceeding a bound returns an error, never partial counts.

  Issues are ordered by recorded issue start, oldest first, then stable ID; unknown
  ages sort last. Cursors are bound to instance, scope, actor and kind. Each page is
  a fresh observation: return to the first page to discover newly added earlier
  issues. Issue classification grants no command authority. Capacity/budget admission
  denials are historical failures and are not represented as active blockers.
  """
  @spec attention(instance(), context(), keyword()) :: result()
  def attention(instance, context, options \\ []) do
    query = Map.merge(%{schema_version: 1, limit: 20}, Map.new(options))
    call(fn -> :loom_query.attention(instance, context, query) end)
  end

  @doc """
  Buckets currently terminal runs by finish time, independently of their creation
  date. Requires `:from_unix_ms`, `:before_unix_ms` and `:bucket_ms`; at most 120
  half-open buckets. Optional `:search`, `:status` and `:scan_limit` (1..200_000)
  retain list/read authority. Nonterminal status filters return empty buckets.
  The bound includes matching-time candidates and terminal records with unknown
  finish time, before search/read filtering. Oversize queries return an error.
  `unplaced_terminal_count` identifies readable matching records with no valid
  finish timestamp; they cannot be assigned to this interval and are not totals.
  Duration includes waiting since creation; missing or reversed timestamps stay
  unknown. Percentiles use nearest rank. This is current terminal state, not an
  immutable ledger: retry/resume can remove a previous terminal observation.
  """
  @spec history(instance(), context(), keyword()) :: result()
  def history(instance, context, options) do
    query = Map.merge(%{schema_version: 1}, Map.new(options))
    call(fn -> :loom_query.history(instance, context, query) end)
  end

  @doc """
  Reads host-reported executor inventory for the exact context scope, independently
  of workflow search, status, pagination and time range. Requires `:observe_executors`
  and per-row `:observe_executor` authority. Stale/future/missing timestamps yield
  unknown current health and capacity; last reported health remains labelled.
  Missing providers, callback failures and malformed snapshots have distinct status
  values with no rows. A successful empty snapshot means no visible reported entries,
  not proof that no physical executors exist. See `Loom.ExecutorInventory`.
  """
  @spec executors(instance(), context()) :: result()
  def executors(instance, context) do
    call(fn -> :loom_query.executors(instance, context, %{schema_version: 1}) end)
  end

  @doc "Read authorized host service identity, workflow registry and sandbox observations. See `Loom.ServiceResources`."
  def resources(instance, context),
    do: call(fn -> :loom_query.resources(instance, context, %{schema_version: 1}) end)

  @doc """
  Submit retained, host-reported attempt evidence, including late usage or corrections.
  Requires `:report_attempt` authority, an exact target, `command_id`, `expected_revision`
  (initially 0), and a nonblank `reason`. Optional `measurements` replace absolute
  counters; optional `attribution` replaces host-supplied identities. Omitted fields
  retain their effective value. `attempt/5` returns the revision and audit history.
  Identical command replay is idempotent; at most 32 revisions are retained per attempt.
  These reports do not settle charges or alter execution outcomes.
  """
  @spec report_attempt(instance(), context(), map()) :: result()
  def report_attempt(instance, context, command) do
    call(fn -> :loom_control.report_attempt(instance, context, command) end)
  end

  @doc """
  Reads bounded evidence for an exact attempt of a workflow step. Inputs and
  outputs are limited to 16 KiB each (omitted values retain their digest); logs
  contain at most the last 16 KiB. Every call rechecks current read authority.
  This reads captured evidence; it is not a process-output subscription.
  `usage_history` contains the original/effective verified charge and up to 32
  durable correction records: sequence, actor, command, recorded time, previous/new
  amounts and receipt SHA-256 fingerprints. Private receipt references, receipt
  bodies and free-form correction reasons are never projected. Unsettled usage
  stays unknown, including completed attempts without verified receipts.
  """
  @spec attempt(instance(), context(), binary(), binary(), binary()) :: result()
  def attempt(instance, context, workflow_id, step_id, attempt_id) do
    call(fn ->
      :loom_query.attempt(instance, context, %{
        schema_version: 1,
        workflow_id: workflow_id,
        step_id: step_id,
        attempt_id: attempt_id
      })
    end)
  end

  @spec events(instance(), context(), binary(), keyword()) :: result()
  @doc """
  Page retained workflow events by sequence. Optional `types: [\"workflow_gate_decided\"]`
  filters before pagination (1–16 event type strings); omission includes all types.
  Cursors remain workflow sequences and normal retention/read authority still apply.
  An empty filtered page does not establish that no earlier, expired events existed.
  """
  def events(instance, context, workflow_id, options \\ []) do
    query = Map.merge(%{schema_version: 1, after_sequence: 0, limit: 100}, Map.new(options))

    call(fn ->
      :loom_query.events(instance, context, Map.put(query, :workflow_id, workflow_id))
    end)
  end

  @doc """
  Reads retained attempt history, including attempts outside `get/3`'s five-attempt tail.

  Rows follow definition step order, then numeric attempt order; unattempted steps
  have `attempt: :null`. Each page includes recorded timing boundaries for the whole
  retained set. Payloads and logs are read separately with `attempt/5`.

  Gate rows also contain `approval_wait`, the latest recorded wait's state,
  start/finish timestamps and revisions, duration, exit status and occurrence.
  `omitted_occurrences` and `earlier_history_unknown` disclose incomplete coverage.
  Missing or reversed endpoints have null duration; open waits are not extrapolated.
  Wait timing is independent of event retention. These compatibility fields expose only the latest occurrence.

  `step_timings` contains one entry per step represented on the page, with step
  identity, kind, current status, full `retained_attempt_count`, `dependency_wait`
  for dependent steps and `approval_wait` for gates. Wait fields follow the same
  boundary/coverage contract. Waits never add rows or attach to an attempt;
  row counts and cursor membership are unchanged. Latest waits are available on
  every page containing that step. Dependency duration measures recorded waiting
  state, including readiness processing delay. Root steps have no dependency wait.

  Set `:include_waits` to true for timeline history: rows also contain independent
  `wait` records with `wait_id`, `kind`, occurrence number, recorded boundaries,
  and nullable `attempt_id`. An admission link is recorded atomically, never
  inferred from timestamps; retries do not inherit it. Rows follow definition
  order, then recorded start time (unknown first, stable identity breaks ties).
  Waits replace unattempted placeholders and count toward the same page limit.
  `step_timings.wait_coverage` reports retained/total/omitted counts and unknown
  earlier history separately for each kind. At most 64 occurrences per step/kind
  and 256 archived occurrences across a workflow are retained, in addition to
  each current wait. Existing latest-only records remain readable; overwritten
  intervals cannot be recovered. A new wait or retention change invalidates a
  timeline cursor. Attempt-only paging remains the default.

  Options: `:include_waits` (boolean, default false), `:limit` (1–100, default 40),
  `:cursor` (opaque), and `:attempt_scan_limit` (1–10,000, default 10,000). A scan overflow returns
  `:query_limit_exceeded`, never a partial page. Cursors bind instance, scope,
  workflow, page size and row membership. Status/timing updates keep them valid;
  retries or retention changes return `:stale_cursor`. Restart from an empty cursor.
  Each read rechecks current authority. Cursors confer no access.
  """
  def attempts(instance, context, workflow_id, options \\ []) do
    query = Map.merge(%{schema_version: 1, limit: 40}, Map.new(options))

    call(fn ->
      :loom_query.attempts(instance, context, Map.put(query, :workflow_id, workflow_id))
    end)
  end

  @doc """
  Reads explicit model/tool spans for an exact retained attempt.

  Options: `:after_sequence` (insertion ordinal, default 0), `:limit` (1–64,
  default 64). Parents precede children in insertion order. Each page rechecks
  read authority and exact workflow/step/attempt ownership. Completion updates
  do not change ordinals; refresh from 0 to observe them. The integer cursor is
  scoped by the request identities, grants no authority, and is not a snapshot.

  At most 64 spans are retained with the attempt independently of rolling logs.
  Coverage is instrumented-only; limits, disabled capture and an ahead cursor
  are explicit. Empty results do not mean no model/tool calls occurred. Producer
  wall-clock timestamps or adapter-observed event intervals are distinguished by
  `clock`; both are unverified. Reversed clocks yield no
  duration and open spans have no estimated end.
  """
  def spans(instance, context, workflow_id, step_id, attempt_id, options \\ []) do
    query = Map.merge(%{schema_version: 1, after_sequence: 0, limit: 64}, Map.new(options))

    call(fn ->
      :loom_query.spans(
        instance,
        context,
        Map.merge(query, %{
          workflow_id: workflow_id,
          step_id: step_id,
          attempt_id: attempt_id
        })
      )
    end)
  end

  @doc """
  Reads declared child runs for an exact parent attempt, including current status.

  `:limit` is 1–64 (default 64), `:after_sequence` is an insertion ordinal
  (default 0). Each target rechecks read authority. Unavailable targets retain
  only their ordinal and `availability: :unavailable`; IDs and names are withheld.
  Refresh from zero to observe status updates. Empty means none declared, not
  proof that no external or uninstrumented work happened. `Loom.get/3` includes
  the authorized `parent_run` backlink, or `:null` when none was declared.
  """
  def child_runs(instance, context, workflow_id, step_id, attempt_id, options \\ []) do
    query = Map.merge(%{schema_version: 1, after_sequence: 0, limit: 64}, Map.new(options))

    call(fn ->
      :loom_query.child_runs(
        instance,
        context,
        Map.merge(query, %{
          workflow_id: workflow_id,
          step_id: step_id,
          attempt_id: attempt_id
        })
      )
    end)
  end

  @doc "Reads a bounded, authorized page of activity for an exact attempt."
  def activity(instance, context, workflow_id, step_id, attempt_id, options \\ []) do
    query = Map.merge(%{schema_version: 1, after_sequence: 0, limit: 64}, Map.new(options))

    call(fn ->
      :loom_query.activity(
        instance,
        context,
        Map.merge(query, %{
          workflow_id: workflow_id,
          step_id: step_id,
          attempt_id: attempt_id
        })
      )
    end)
  end

  @doc """
  Sum absolute attempt counters across all retained attempts of one workflow.
  `metrics` is a list of `%{name: binary, unit: binary}`. Missing fields, active
  attempts and conflicts keep totals unknown; `reported_value` is the known sum.
  Includes failed, uncertain and superseded attempts, independently of the latest
  five attempts shown in snapshots. `:attempt_scan_limit` defaults to 10,000.
  These reports are unverified and separate from financial budget accounting.

  `include_contributors`, `contributor_cursor` and `contributor_limit` expose the
  exact retained attempt reports behind the totals, using the same coherent read.
  Limits and snapshot-change behavior match the accounting contributor contract
  in `list/3`. Child workflows and activity-level nested counters are not added.
  """
  def measurements(instance, context, workflow_id, metrics, options \\ []) do
    query =
      Map.merge(Map.new(options), %{schema_version: 1, workflow_id: workflow_id, metrics: metrics})

    call(fn -> :loom_query.measurements(instance, context, query) end)
  end

  @doc "Starts acknowledged activity polling; see `Loom.ActivitySubscription`."
  def subscribe_activity(instance, context, workflow_id, step_id, attempt_id, options \\ []) do
    options = options |> Map.new() |> Map.put_new(:subscriber, self())

    Loom.ActivitySubscription.start_link(
      Map.merge(options, %{
        instance: instance,
        context: context,
        workflow_id: workflow_id,
        step_id: step_id,
        attempt_id: attempt_id
      })
    )
  end

  @doc """
  Starts a linked event subscription for the caller. Acknowledge each batch with
  `Loom.Subscription.ack/2`. See `Loom.Subscription` for delivery and recovery rules.
  """
  def subscribe(instance, context, workflow_id, options \\ []) do
    options = options |> Map.new() |> Map.put_new(:subscriber, self())

    Loom.Subscription.start_link(
      Map.merge(options, %{instance: instance, context: context, workflow_id: workflow_id})
    )
  end

  # A stopped/restarting instance is an expected lifecycle condition. Protocol
  # errors remain native maps; programmer exceptions are deliberately not hidden.
  defp call(fun) do
    fun.()
  catch
    :exit, _ -> {:error, %{schema_version: 1, code: :unavailable}}
    # The supervisor-owned ETS store can disappear during a concurrent stop.
    :error, :badarg -> {:error, %{schema_version: 1, code: :unavailable}}
  end
end
