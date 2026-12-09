# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.ActivitySubscription do
  @moduledoc """
  Linked cursor polling with one unacknowledged activity page at a time.

  Receives `{:loom_activity, pid, page}`. Acknowledge `page.next_cursor` using
  `ack/2` from the subscriber process, after processing/deduplicating entries by
  attempt/sequence. Even the first empty page is delivered for capture metadata.
  `gap` reports records evicted before your cursor; `cursor_ahead` reports a cursor
  beyond retained history (for example after loss of an ephemeral store).

  Reconnect using the last processed cursor and fresh context. Every poll rechecks
  authority. Errors send `{:loom_subscription_error, pid, error}` then stop.
  Subscriber death stops polling. Options: `after_sequence: 0`, `limit: 64`,
  `interval: 250` (10..60000 ms), `subscriber: self()`.
  """
  use GenServer, restart: :temporary

  def child_spec(options) do
    %{
      id: {__MODULE__, make_ref()},
      start: {__MODULE__, :start_link, [options]},
      restart: :temporary
    }
  end

  def start_link(options) do
    options = Map.new(options)

    with :ok <- validate(options), {:ok, page} <- read(options) do
      GenServer.start_link(__MODULE__, {options, page})
    end
  end

  def ack(pid, cursor), do: GenServer.call(pid, {:ack, cursor})

  @impl true
  def init({options, page}) do
    state = Map.merge(%{after_sequence: 0, limit: 64, interval: 250}, options)

    {:ok,
     Map.merge(state, %{pending: nil, seen: nil, monitor: Process.monitor(options.subscriber)}),
     {:continue, {:deliver, page}}}
  end

  @impl true
  def handle_continue({:deliver, page}, state), do: deliver(page, state)

  @impl true
  def handle_call(
        {:ack, cursor},
        {subscriber, _},
        %{subscriber: subscriber, pending: cursor} = state
      )
      when is_integer(cursor) do
    Process.send_after(self(), :poll, 0)
    {:reply, :ok, %{state | pending: nil, after_sequence: cursor}}
  end

  def handle_call({:ack, _}, _, state), do: {:reply, {:error, :invalid_ack}, state}

  @impl true
  def handle_info(:poll, %{pending: nil} = state) do
    case read(state) do
      {:ok, page} ->
        deliver(page, state)

      {:error, error} ->
        send(state.subscriber, {:loom_subscription_error, self(), error})
        {:stop, :normal, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _, _}, %{monitor: monitor} = state),
    do: {:stop, :normal, state}

  def handle_info(_, state), do: {:noreply, state}

  defp deliver(page, state) do
    seen =
      Map.take(page, [
        :first_sequence,
        :last_sequence,
        :capture_enabled,
        :capture_limit_reached,
        :cursor_ahead
      ])

    if page.entries == [] and seen == state.seen do
      Process.send_after(self(), :poll, state.interval)
      {:noreply, state}
    else
      send(state.subscriber, {:loom_activity, self(), page})
      {:noreply, %{state | pending: page.next_cursor, seen: seen}}
    end
  end

  defp read(options) do
    Loom.activity(
      options.instance,
      options.context,
      options.workflow_id,
      options.step_id,
      options.attempt_id,
      after_sequence: Map.get(options, :after_sequence, 0),
      limit: Map.get(options, :limit, 64)
    )
  end

  defp validate(options) do
    required = [:instance, :context, :workflow_id, :step_id, :attempt_id, :subscriber]
    interval = Map.get(options, :interval, 250)

    if Enum.all?(required, &Map.has_key?(options, &1)) and is_pid(options.subscriber) and
         Enum.all?(Map.keys(options), &(&1 in (required ++ [:after_sequence, :limit, :interval]))) and
         is_integer(interval) and interval >= 10 and interval <= 60_000 do
      :ok
    else
      {:error, %{schema_version: 1, code: :invalid_subscription_options}}
    end
  end
end
