# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client do
  @doc "Deliver a named signal to the reviewed waiting step; preserve the command on transport retry."
  # A signal with "wait_ms" may be held until its step waits: wait that long more.
  def signal(client, id, command),
    do:
      Loom.Client.Transport.request(
        held(client, Map.get(command, "wait_ms", Map.get(command, :wait_ms, 0))),
        :post,
        "/v1/runs/" <> URI.encode_www_form(id) <> "/signals",
        command
      )

  defp held(client, wait) when is_integer(wait) and wait > 0,
    do: Map.update(client, :timeout, 10_000 + wait, &(&1 + wait))

  defp held(client, _), do: client

  @moduledoc """
  Engine-independent v1 HTTP client. Returns string-keyed JSON maps.

  Configure `%{url: "https://loom.example", token: token, timeout: 10_000}`.
  Commands require caller-owned stable IDs and reviewed revisions. This client
  never retries automatically: after a transport error the outcome is unknown;
  replay the identical command to recover its receipt. Events use bounded pages.
  """

  def submit(client, command), do: request(client, :post, "/v1/runs", command)
  def capabilities(client), do: request(client, :get, "/v1/capabilities")
  def authoring_schema(client), do: request(client, :get, "/v1/authoring/schema")

  def authoring_catalogue(client, options \\ []),
    do: get_query(client, "/v1/authoring/catalogue", options)

  def validate_definition(client, definition),
    do: request(client, :post, "/v1/authoring/validate", %{"definition" => definition})

  def capacity(client), do: request(client, :get, "/v1/admin/capacity")
  def set_capacity(client, command), do: request(client, :post, "/v1/admin/capacity", command)

  def capacity_result(client, id),
    do: request(client, :get, "/v1/admin/capacity/commands/" <> segment(id))

  def outstanding_capacity(client), do: request(client, :get, "/v1/admin/outstanding-capacity")

  def set_outstanding_capacity(client, command),
    do: request(client, :post, "/v1/admin/outstanding-capacity", command)

  def outstanding_capacity_result(client, id),
    do: request(client, :get, "/v1/admin/outstanding-capacity/commands/" <> segment(id))

  def definition_pause(client, name),
    do: request(client, :get, "/v1/definitions/" <> segment(name) <> "/pause")

  def set_definition_pause(client, name, command),
    do: request(client, :post, "/v1/definitions/" <> segment(name) <> "/pause", command)

  def worker_build(client), do: request(client, :get, "/v1/admin/worker-build")

  @doc """
  A run read token for a browser: it reads `run` and its stream, nothing else,
  until it expires (`ttl_seconds` 60–86,400, default 3,600). Needs the server's
  `read_tokens` secret; see `Loom.Server.ReadToken`.
  """
  def create_read_token(client, run, command \\ %{}),
    do: request(client, :post, "/v1/runs/#{URI.encode_www_form(run)}/read-tokens", command)

  @doc "Shared rate limiters and their busiest buckets (see `Loom.rate_limits/2`)."
  def rate_limits(client), do: request(client, :get, "/v1/rate-limits")

  @doc "Drop the caller's scope's cross-run cache entries in one namespace (see `Loom.clear_step_cache/3`)."
  def clear_step_cache(client, namespace),
    do: request(client, :post, "/v1/step-cache/clear", %{"namespace" => namespace})

  @doc "Read one key of the caller's scope's durable memory (see `Loom.get_memory/4`)."
  def get_memory(client, store, key),
    do: request(client, :get, "/v1/memory/" <> segment(store) <> "/" <> segment(key))

  @doc """
  Write one key of the caller's scope's durable memory (see `Loom.put_memory/6`);
  `expected_revision:` makes it conditional (0: the key must not exist).
  """
  def put_memory(client, store, key, value, opts \\ []),
    do:
      request(
        client,
        :post,
        "/v1/memory/" <> segment(store) <> "/" <> segment(key),
        memory_body(opts) |> Map.put("value", value)
      )

  @doc "Delete one key of the caller's scope's durable memory (see `Loom.delete_memory/5`)."
  def delete_memory(client, store, key, opts \\ []),
    do:
      request(
        client,
        :post,
        "/v1/memory/" <> segment(store) <> "/" <> segment(key) <> "/delete",
        memory_body(opts)
      )

  @doc "List keys of one store of the caller's scope's durable memory (see `Loom.list_memory/4`)."
  def list_memory(client, store, opts \\ []) do
    query =
      URI.encode_query(for {k, v} <- Keyword.take(opts, [:prefix, :after, :limit]), do: {k, v})

    request(
      client,
      :get,
      "/v1/memory/" <> segment(store) <> if(query == "", do: "", else: "?" <> query)
    )
  end

  defp memory_body(opts),
    do:
      for(
        {k, v} <- Keyword.take(opts, [:expected_revision, :ttl_ms]),
        into: %{},
        do: {Atom.to_string(k), v}
      )

  @doc "Add, change or remove one shared rate limiter (see `Loom.set_rate_limit/3`)."
  def set_rate_limit(client, command), do: request(client, :post, "/v1/rate-limits", command)

  @doc "The creating actor's receipt for one `set_rate_limit/2` command."
  def rate_limit_result(client, command_id),
    do: request(client, :get, "/v1/rate-limits/commands/#{URI.encode_www_form(command_id)}")

  @doc "Circuit breakers and their state (see `Loom.circuit_breakers/2`)."
  def circuit_breakers(client), do: request(client, :get, "/v1/circuit-breakers")

  @doc "Force a circuit breaker open or closed, or back to auto (see `Loom.set_circuit_breaker/3`)."
  def set_circuit_breaker(client, command),
    do: request(client, :post, "/v1/circuit-breakers", command)

  @doc "The creating actor's receipt for one `set_circuit_breaker/2` command."
  def circuit_breaker_result(client, command_id),
    do: request(client, :get, "/v1/circuit-breakers/commands/#{URI.encode_www_form(command_id)}")

  def set_worker_build(client, command),
    do: request(client, :post, "/v1/admin/worker-build", command)

  def worker_build_result(client, id),
    do: request(client, :get, "/v1/admin/worker-build/commands/" <> segment(id))

  @doc "Rewind the finished runs a bad worker build ran steps of (bad-deploy recovery); see `Loom.recover_build/3`."
  def recover_build(client, command),
    do: request(client, :post, "/v1/admin/worker-build/recover", command)

  def budget(client), do: request(client, :get, "/v1/admin/budget")
  def set_budget(client, command), do: request(client, :post, "/v1/admin/budget", command)

  def budget_result(client, id),
    do: request(client, :get, "/v1/admin/budget/commands/" <> segment(id))

  def executors(client), do: request(client, :get, "/v1/executors")
  def resources(client), do: request(client, :get, "/v1/resources")
  def telemetry(client), do: request(client, :get, "/v1/telemetry")

  def report_attempt(client, id, step, attempt, command),
    do: request(client, :post, attempt_path(id, step, attempt) <> "/reports", command)

  def correct_usage(client, id, step, attempt, command),
    do: request(client, :post, attempt_path(id, step, attempt) <> "/usage-corrections", command)

  def submit_child(client, id, step, attempt, command),
    do: request(client, :post, attempt_path(id, step, attempt) <> "/child-runs", command)

  def measurements(client, id, metrics, options \\ []),
    do:
      get_query(client, path(id) <> "/measurements", [{:metrics, metrics} | Enum.to_list(options)])

  def subscribe(client, id, options \\ []),
    do: Loom.Client.Subscription.start_link(client, path(id) <> "/events", :events, options)

  def subscribe_activity(client, id, step, attempt, options \\ []),
    do:
      Loom.Client.Subscription.start_link(
        client,
        attempt_path(id, step, attempt) <> "/activity",
        :activity,
        options
      )

  def get(client, id), do: request(client, :get, path(id))
  def list(client, options \\ []), do: get_query(client, "/v1/runs", options)

  def create_event_trigger(client, command),
    do: request(client, :post, "/v1/event-triggers", command)

  def event_triggers(client), do: request(client, :get, "/v1/event-triggers")
  def event_trigger(client, id), do: request(client, :get, "/v1/event-triggers/" <> segment(id))

  def set_event_trigger(client, id, command),
    do: request(client, :post, "/v1/event-triggers/" <> segment(id) <> "/set", command)

  def publish_event(client, event), do: request(client, :post, "/v1/events", event)

  @doc "Submit 1..100 runs (each a `submit/2` body) in one call; items succeed or fail independently."
  def submit_many(client, runs), do: request(client, :post, "/v1/runs/bulk", %{"runs" => runs})

  def send_request(client, id, body), do: request(client, :post, path(id) <> "/requests", body)

  @doc "Set or delete a run's metadata keys: `[%{\"op\" => \"set\", \"key\" => k, \"value\" => v}]`."
  def update_metadata(client, id, updates),
    do: request(client, :post, path(id) <> "/metadata", %{"updates" => updates})

  @doc "Send a message to a run's inbox: `%{\"message_id\" => id, \"value\" => json}`."
  def send_message(client, id, body), do: request(client, :post, path(id) <> "/messages", body)

  def query(client, id, body), do: request(client, :post, path(id) <> "/queries", body)

  def message_with_start(client, body),
    do: request(client, :post, "/v1/runs/message-with-start", body)

  @doc "Run a recorded run's definition again: `%{\"command_id\" => id}` with optional `input`."
  def replay(client, id, body), do: request(client, :post, path(id) <> "/replay", body)

  @doc """
  Run a finished run again from one step, reusing the other steps' recorded
  results: `%{"command_id" => id, "step_id" => step}` with optional `host_run_id`.
  """
  def rewind(client, id, body), do: request(client, :post, path(id) <> "/rewind", body)

  @doc """
  Fork a run, active or finished, from one step: a rewind that may start from a
  run that is still active. Takes rewind's body; a step still running outside the
  forked part refuses it (`step_still_running`).
  """
  def fork(client, id, body), do: request(client, :post, path(id) <> "/fork", body)

  @doc "Complete a waitpoint token with a JSON `value`; the token itself is the authority."
  def complete_waitpoint(client, token, value, options \\ []) do
    wait = Keyword.get(options, :wait_ms, 0)
    body = if wait > 0, do: %{"value" => value, "wait_ms" => wait}, else: %{"value" => value}
    request(held(client, wait), :post, "/v1/waitpoints/" <> URI.encode_www_form(token), body)
  end

  def stream(client, id, options \\ []),
    do: get_query(client, path(id) <> "/stream", options)

  def journal(client, id, step),
    do: get_query(client, path(id) <> "/steps/" <> segment(step) <> "/journal", [])

  @doc "A recorded step's envelope and status, for replay checking."
  def replay_step(client, id, step),
    do: get_query(client, path(id) <> "/steps/" <> segment(step) <> "/replay", [])

  @doc """
  Answer one journal request of code being replay-checked against the recorded
  step: `%{"requested" => keys, "request" => begin}` or `%{"requested" => keys, "done" => true}`.
  """
  def replay_check(client, id, step, body),
    do: request(client, :post, path(id) <> "/steps/" <> segment(step) <> "/replay-check", body)

  def attempts(client, id, options \\ []),
    do: get_query(client, path(id) <> "/attempts", options)

  def attempt(client, id, step, attempt),
    do: request(client, :get, attempt_path(id, step, attempt))

  def activity(client, id, step, attempt, options \\ []),
    do: get_query(client, attempt_path(id, step, attempt) <> "/activity", options)

  def spans(client, id, step, attempt, options \\ []),
    do: get_query(client, attempt_path(id, step, attempt) <> "/spans", options)

  def child_runs(client, id, step, attempt, options \\ []),
    do: get_query(client, attempt_path(id, step, attempt) <> "/child-runs", options)

  def cancel(client, id, command), do: request(client, :post, path(id) <> "/cancel", command)

  @doc "Pause a run: `%{\"command_id\" => id, \"reason\" => text}`. See `Loom.pause/3`."
  def pause(client, id, command), do: request(client, :post, path(id) <> "/pause", command)

  @doc "Unpause a paused run. See `Loom.unpause/3`."
  def unpause(client, id, command), do: request(client, :post, path(id) <> "/unpause", command)

  @doc "Answer a question a journaled step asked. See `Loom.answer/3`."
  def answer(client, id, command), do: request(client, :post, path(id) <> "/answers", command)

  @doc "Complete or skip a stuck step. See `Loom.resolve_step/3`."
  def resolve_step(client, id, command),
    do: request(client, :post, path(id) <> "/resolve-step", command)

  @doc "Score a run's result, in any status. See `Loom.score_run/3`."
  def score_run(client, id, command), do: request(client, :post, path(id) <> "/scores", command)

  @doc "Average scores per workflow, worker build and name. See `Loom.score_summary/3`."
  def score_summary(client, opts \\ []) do
    query = URI.encode_query(Keyword.take(opts, [:workflow, :worker_build, :name]))
    request(client, :get, "/v1/scores" <> if(query == "", do: "", else: "?" <> query))
  end

  @doc "Replace a run's breakpoints, where it pauses by itself. See `Loom.set_breakpoints/3`."
  def set_breakpoints(client, id, command),
    do: request(client, :post, path(id) <> "/breakpoints", command)

  @doc "Move the timer of a step that sleeps or waits. See `Loom.reschedule_timer/3`."
  def reschedule_timer(client, id, command),
    do: request(client, :post, path(id) <> "/reschedule", command)

  def decide_gate(client, id, command),
    do: request(client, :post, path(id) <> "/gate-decisions", command)

  def events(client, id, options \\ []), do: get_query(client, path(id) <> "/events", options)

  def sessions(client, options \\ []), do: get_query(client, "/v1/sessions", options)
  def aggregate(client, options \\ []), do: get_query(client, "/v1/run-aggregates", options)
  def history(client, options \\ []), do: get_query(client, "/v1/run-history", options)
  def attention(client, options \\ []), do: get_query(client, "/v1/attention", options)
  def event_feed(client, options \\ []), do: get_query(client, "/v1/events", options)
  def scheduled_runs(client, options \\ []), do: get_query(client, "/v1/scheduled-runs", options)
  def schedules(client, options \\ []), do: get_query(client, "/v1/schedules", options)
  def retry(client, id, command), do: request(client, :post, path(id) <> "/retry", command)
  def resume(client, id, command), do: request(client, :post, path(id) <> "/resume", command)

  def reconcile(client, id, command),
    do: request(client, :post, path(id) <> "/reconcile", command)

  def cancel_effect(client, id, command),
    do: request(client, :post, path(id) <> "/cancel-effect", command)

  def schedule_retry(client, id, command),
    do: request(client, :post, path(id) <> "/schedule-retry", command)

  def cancel_retry(client, id, command),
    do: request(client, :post, path(id) <> "/cancel-retry", command)

  def bulk_cancel(client, command), do: request(client, :post, "/v1/bulk/cancel", command)
  def bulk_retry(client, command), do: request(client, :post, "/v1/bulk/retry", command)

  @doc """
  Act on the runs a search selects: `%{"command_id", "reason", "operation",
  "selection" => %{...list filters}}`. See `Loom.bulk_select/3`.
  """
  def bulk_select(client, command), do: request(client, :post, "/v1/bulk/select", command)

  @doc "What `bulk_select/2` would act on, without acting. See `Loom.bulk_preview/3`."
  def bulk_preview(client, query), do: request(client, :post, "/v1/bulk/preview", query)

  def bulk_result(client, command_id),
    do: request(client, :get, "/v1/bulk-commands/" <> segment(command_id))

  def create_schedule(client, command), do: request(client, :post, "/v1/schedules", command)
  def schedule(client, id), do: request(client, :get, schedule_path(id))

  def set_schedule(client, id, command),
    do: request(client, :post, schedule_path(id) <> "/set", command)

  def trigger_schedule(client, id, command),
    do: request(client, :post, schedule_path(id) <> "/trigger", command)

  def backfill_schedule(client, id, command),
    do: request(client, :post, schedule_path(id) <> "/backfill", command)

  def schedule_history(client, id, options \\ []),
    do: get_query(client, schedule_path(id) <> "/history", options)

  def schedule_result(client, command_id),
    do: request(client, :get, "/v1/schedule-commands/" <> segment(command_id))

  defp schedule_path(id), do: "/v1/schedules/" <> segment(id)

  defp get_query(client, path, options),
    do:
      request(
        client,
        :get,
        path <>
          "?" <>
          URI.encode_query(
            Enum.map(options, fn {key, value} ->
              encoded = if is_map(value) or is_list(value), do: Jason.encode!(value), else: value
              {key, encoded}
            end)
          )
      )

  defp attempt_path(id, step, attempt),
    do: path(id) <> "/steps/" <> segment(step) <> "/attempts/" <> segment(attempt)

  defp path(id), do: "/v1/runs/" <> segment(id)
  defp segment(id), do: URI.encode(id, &URI.char_unreserved?/1)

  defp request(client, method, path, body \\ nil),
    do: Loom.Client.Transport.request(client, method, path, body)
end
