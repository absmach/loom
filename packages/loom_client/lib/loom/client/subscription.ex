# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Subscription do
  @moduledoc """
  Linked, acknowledged SSE page consumer with bounded buffering and GET reconnects.

  Events send `{:loom_events, pid, events, cursor}`; activity sends
  `{:loom_activity, pid, page}`. Persist a processed cursor before `ack/2`.
  Only the subscriber can acknowledge. No reads occur with an outstanding page.
  Errors send `{:loom_subscription_error, pid, error}` and stop normally; expired
  events and activity gaps require explicit recovery. No cursor is stored durably.
  `stop/1` cancels an in-flight request. Subscriber death also stops the consumer.
  """
  use GenServer, restart: :temporary
  @max_bytes 1_048_576

  def start_link(client, path, kind, options) do
    options = Map.new(options)

    settings =
      Map.merge(
        %{
          subscriber: self(),
          after_sequence: 0,
          limit: if(kind == :events, do: 100, else: 64),
          interval: 250,
          retry_min: 250,
          retry_max: 30_000,
          max_retries: 8
        },
        options
      )

    allowed = [
      :subscriber,
      :after_sequence,
      :limit,
      :interval,
      :retry_min,
      :retry_max,
      :max_retries,
      :types
    ]

    if Enum.all?(Map.keys(options), &(&1 in allowed)) and valid?(settings, kind) do
      GenServer.start_link(__MODULE__, {client, path, kind, settings})
    else
      {:error, %{reason: :invalid_subscription_options}}
    end
  end

  def ack(pid, cursor), do: GenServer.call(pid, {:ack, cursor})
  def stop(pid), do: GenServer.stop(pid, :normal)

  @impl true
  def init({client, path, kind, settings}) do
    state =
      Map.merge(settings, %{
        client: client,
        path: path,
        kind: kind,
        monitor: Process.monitor(settings.subscriber),
        request: nil,
        timer: nil,
        pending: nil,
        seen: nil,
        failures: 0,
        bytes: 0,
        chunks: [],
        handler: nil
      })

    send(self(), :poll)
    {:ok, state}
  end

  @impl true
  def handle_call(
        {:ack, cursor},
        {subscriber, _},
        %{subscriber: subscriber, pending: cursor} = state
      )
      when is_integer(cursor) do
    Process.send_after(self(), :poll, state.interval)
    {:reply, :ok, %{state | pending: nil, after_sequence: cursor}}
  end

  def handle_call({:ack, _}, _, state), do: {:reply, {:error, :invalid_ack}, state}

  @impl true
  def handle_info(:poll, %{request: nil, pending: nil} = state) do
    params = [after_sequence: state.after_sequence, limit: state.limit]

    params =
      if Map.has_key?(state, :types),
        do: params ++ [types: Jason.encode!(state.types)],
        else: params

    url =
      String.trim_trailing(state.client.url, "/") <> state.path <> "?" <> URI.encode_query(params)

    headers = [
      {~c"authorization", String.to_charlist("Bearer " <> state.client.token)},
      {~c"accept", ~c"text/event-stream"}
    ]

    timeout = Map.get(state.client, :timeout, 10_000)

    case :httpc.request(
           :get,
           {String.to_charlist(url), headers},
           [timeout: timeout, connect_timeout: timeout, autoredirect: false, autoretry: 0],
           sync: false,
           stream: {:self, :once},
           body_format: :binary
         ) do
      {:ok, ref} ->
        timer = Process.send_after(self(), {:timeout, ref}, timeout)
        {:noreply, %{state | request: ref, timer: timer, chunks: [], bytes: 0, handler: nil}}

      {:error, detail} ->
        failed(%{reason: :transport_error, detail: detail}, state)
    end
  end

  def handle_info({:http, {ref, :stream_start, headers, handler}}, %{request: ref} = state) do
    if content_type?(headers) do
      :httpc.stream_next(handler)
      {:noreply, %{state | handler: handler}}
    else
      failed(%{reason: :invalid_response}, state)
    end
  end

  def handle_info({:http, {ref, :stream, bytes}}, %{request: ref} = state) do
    if state.bytes + byte_size(bytes) <= @max_bytes do
      :httpc.stream_next(state.handler)
      {:noreply, %{state | bytes: state.bytes + byte_size(bytes), chunks: [bytes | state.chunks]}}
    else
      failed(%{reason: :response_too_large}, state)
    end
  end

  def handle_info({:http, {ref, :stream_end, _}}, %{request: ref} = state) do
    bytes = state.chunks |> Enum.reverse() |> IO.iodata_to_binary()
    consume(bytes, clear(state))
  end

  def handle_info({:http, {ref, {{_, status, _}, headers, bytes}}}, %{request: ref} = state) do
    cond do
      byte_size(bytes) > @max_bytes ->
        failed(%{reason: :response_too_large}, state)

      status == 200 and content_type?(headers) ->
        consume(bytes, clear(state))

      true ->
        error =
          case Jason.decode(bytes) do
            {:ok, response} -> %{status: status, response: response}
            _ -> %{status: status, reason: :invalid_response}
          end

        failed(error, state)
    end
  end

  def handle_info({:http, {ref, {:error, reason}}}, %{request: ref} = state),
    do: failed(%{reason: :transport_error, detail: reason}, state)

  def handle_info({:timeout, ref}, %{request: ref} = state),
    do: failed(%{reason: :transport_error, detail: :timeout}, state)

  def handle_info({:DOWN, ref, :process, _, _}, %{monitor: ref} = state),
    do: {:stop, :normal, state}

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state) do
    clear(state)
    :ok
  end

  defp consume(bytes, state) do
    case Loom.Client.SSE.decode(bytes, state.kind, state.after_sequence, state.limit) do
      {:ok, page} -> deliver(page, %{state | failures: 0})
      {:error, error} -> failed(error, state)
    end
  end

  defp deliver(page, %{kind: :activity} = state) when is_map_key(page, "gap") do
    if page["gap"] or page["cursor_ahead"] do
      failed(%{reason: :cursor_recovery_required, page: page}, state)
    else
      deliver_page(page, state)
    end
  end

  defp deliver(page, state), do: deliver_page(page, state)

  defp deliver_page(page, state) do
    rows = page[if(state.kind == :events, do: "events", else: "entries")]
    seen = Map.drop(page, ["entries", "next_cursor", "has_more"])
    notify = rows != [] or (state.kind == :activity and seen != state.seen)

    if notify do
      message =
        if state.kind == :events,
          do: {:loom_events, self(), rows, page["next_cursor"]},
          else: {:loom_activity, self(), page}

      send(state.subscriber, message)
      {:noreply, %{state | pending: page["next_cursor"], seen: seen}}
    else
      Process.send_after(self(), :poll, state.interval)
      # Empty filtered pages contain no unprocessed events; advancing is safe.
      {:noreply, %{state | after_sequence: page["next_cursor"]}}
    end
  end

  defp failed(error, state) do
    state = clear(state)
    retryable = error[:reason] == :transport_error or error[:status] in [429, 502, 503, 504]

    if retryable and state.failures < state.max_retries do
      delay = min(state.retry_max, state.retry_min * Integer.pow(2, state.failures))

      send(
        state.subscriber,
        {:loom_subscription_retry, self(),
         %{attempt: state.failures + 1, delay_ms: delay, error: error}}
      )

      Process.send_after(self(), :poll, delay)
      {:noreply, %{state | failures: state.failures + 1}}
    else
      send(state.subscriber, {:loom_subscription_error, self(), error})
      {:stop, :normal, state}
    end
  end

  defp clear(state) do
    if state.request, do: :httpc.cancel_request(state.request)
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | request: nil, timer: nil, chunks: [], bytes: 0, handler: nil}
  end

  defp content_type?(headers),
    do:
      Enum.any?(headers, fn {key, value} ->
        String.downcase(to_string(key)) == "content-type" and
          String.starts_with?(to_string(value), "text/event-stream")
      end)

  defp valid?(s, kind) do
    is_pid(s.subscriber) and is_integer(s.after_sequence) and
      s.after_sequence in 0..9_007_199_254_740_991 and
      is_integer(s.limit) and s.limit >= 1 and s.limit <= if(kind == :events, do: 100, else: 64) and
      is_integer(s.interval) and s.interval in 10..60_000 and is_integer(s.retry_min) and
      s.retry_min in 10..60_000 and
      is_integer(s.retry_max) and s.retry_max >= s.retry_min and s.retry_max <= 60_000 and
      is_integer(s.max_retries) and s.max_retries in 0..16 and
      (not Map.has_key?(s, :types) or
         (kind == :events and is_list(s.types) and length(s.types) in 1..16 and
            Enum.all?(s.types, &(is_binary(&1) and byte_size(&1) in 1..256))))
  end
end
