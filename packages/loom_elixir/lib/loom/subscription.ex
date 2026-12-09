# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Subscription do
  @moduledoc """
  Authorized cursor polling with one unacknowledged event page at a time.

  Receives `{:loom_events, subscription_pid, events, cursor}`. After processing the
  page, call `ack(subscription_pid, cursor)` from the subscriber process. There is
  no polling or delivery while a page is outstanding. Every new page rechecks host
  authorization through the Events and Query API.

  On errors, receives `{:loom_subscription_error, subscription_pid, error}` and
  stops normally. Reconnect with fresh context and your last processed cursor.
  Delivery is at least once across reconnects; deduplicate by workflow/sequence.
  `:cursor_expired` means earlier events were pruned; `:cursor_ahead` means the
  cursor exceeds stored history (for example after restoring an older backup).
  Both errors include `oldest_cursor` and `latest_cursor`. Read a fresh snapshot,
  then explicitly subscribe from its revision to follow new changes, or query
  from `oldest_cursor` to inspect retained history. Missing events are not replayed.
  This process stores no workflow state or durable cursor. Already delivered data
  cannot be retracted when authority changes. Subscriber death stops polling.

  Options: `:instance`, `:context`, `:workflow_id`, `:subscriber` (required PID),
  `:after_sequence` (0), `:limit` (100), `:interval` (250 ms, minimum 10).
  A supervised subscription is temporary: the host chooses when to reconnect.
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
    # Reject invalid or unauthorized subscriptions before linking a process to
    # the caller. A failed linked init can otherwise terminate a LiveView.
    with :ok <- validate(options),
         {:ok, page} <- read(options) do
      GenServer.start_link(__MODULE__, {options, page})
    end
  end

  def ack(subscription, cursor), do: GenServer.call(subscription, {:ack, cursor})

  @impl true
  def init({options, page}) do
    monitor = Process.monitor(options.subscriber)
    state = Map.merge(%{interval: 250, after_sequence: 0, limit: 100}, options)
    {:ok, Map.merge(state, %{monitor: monitor, pending: nil}), {:continue, {:deliver, page}}}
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
    {:reply, :ok, %{state | after_sequence: cursor, pending: nil}}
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

  defp deliver(%{events: []}, state) do
    Process.send_after(self(), :poll, state.interval)
    {:noreply, state}
  end

  defp deliver(page, state) do
    send(state.subscriber, {:loom_events, self(), page.events, page.next_cursor})
    {:noreply, %{state | pending: page.next_cursor}}
  end

  defp read(state) do
    Loom.events(state.instance, state.context, state.workflow_id,
      after_sequence: Map.get(state, :after_sequence, 0),
      limit: Map.get(state, :limit, 100)
    )
  end

  defp validate(options) do
    allowed = [:instance, :context, :workflow_id, :subscriber, :after_sequence, :limit, :interval]
    interval = Map.get(options, :interval, 250)

    if Enum.all?(Map.keys(options), &(&1 in allowed)) and
         Enum.all?([:instance, :context, :workflow_id, :subscriber], &Map.has_key?(options, &1)) and
         is_pid(options[:subscriber]) and is_integer(interval) and interval >= 10 and
         interval <= 60_000 do
      :ok
    else
      {:error, %{schema_version: 1, code: :invalid_subscription_options}}
    end
  end
end
