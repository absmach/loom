# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule RemoteHost.Sender do
  @moduledoc "Host-supervised outbox dispatcher; native inspection remains strictly read-only."
  use GenServer
  alias RemoteHost.{Receiver, Wire}
  def start_link(config), do: GenServer.start_link(__MODULE__, config, name: __MODULE__)

  @impl true
  def init(config) do
    {:ok, outbox} =
      Loom.Outbox.open({:postgres, Map.fetch!(config, :pool), "remote-host-outbox"}, %{
        retry_delay_ms: 100,
        timeout_ms: 3_000
      })

    if Map.get(config, :auto_dispatch, true), do: Process.send_after(self(), :dispatch, 100)
    {:ok, Map.put(config, :outbox, outbox)}
  end

  @impl true
  def handle_call(:config, _, config), do: {:reply, config, config}

  @impl true
  def handle_info(:dispatch, config) do
    # One supervised batch at a time, at most four due operations per tick.
    case Task.Supervisor.start_child(RemoteHost.Dispatchers, fn -> drain() end) do
      {:ok, task} ->
        {:noreply, Map.put(config, :task, Process.monitor(task))}

      _ ->
        Process.send_after(self(), :dispatch, 100)
        {:noreply, config}
    end
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: ref} = config) do
    Process.send_after(self(), :dispatch, 100)
    {:noreply, Map.delete(config, :task)}
  end

  @impl true
  def format_status(status), do: Map.update(status, :state, %{}, &Map.put(&1, :secret, :redacted))

  def submit(envelope) do
    c = config()
    Loom.Outbox.enqueue(c.outbox, envelope, c.receiver_id)
    # Queue admission is not remote acceptance, even if dispatch wins this race.
    unknown(envelope)
  end

  def inspect_remote(envelope, options \\ %{}) do
    with {:ok, c} <- pinned(envelope, options),
         :ok <- authority(:inspect, c.receiver_id, envelope),
         {:ok, result} <- Wire.request(c, :inspect, envelope),
         :ok <- authority(:inspect, c.receiver_id, envelope) do
      result
    else
      _ -> unknown(envelope)
    end
  end

  def cancel(envelope, options) do
    with {:ok, c} <- pinned(envelope, options),
         :ok <- authority(:fence, c.receiver_id, envelope),
         {:ok, _} <- Loom.Outbox.request_cancel(c.outbox, envelope),
         {:ok, %{state: :settled, result: result}} <-
           Loom.Outbox.dispatch(c.outbox, envelope, callbacks(c)) do
      result
    else
      _ -> unknown(envelope)
    end
  end

  def drain do
    c = config()

    with {:ok, entries} <- Loom.Outbox.pending(c.outbox, 4) do
      Enum.map(entries, fn row ->
        if row.destination == c.receiver_id do
          Loom.Outbox.dispatch(c.outbox, row.envelope, callbacks(c))
        else
          {:error, :receiver_changed}
        end
      end)
    end
  end

  def dispatch(envelope) do
    with {:ok, c} <- pinned(envelope, %{}) do
      Loom.Outbox.dispatch(c.outbox, envelope, callbacks(c))
    end
  end

  def entries do
    c = config()
    Loom.Outbox.pending(c.outbox, 100)
  end

  def executor_snapshot(context), do: RemoteHost.ExecutorInventory.observe(context, config())

  def local(envelope), do: Loom.Outbox.inspect(config().outbox, envelope)

  def verified?(envelope, result) do
    case inspect_remote(envelope) do
      %{outcome: outcome} = expected when outcome in [:running, :completed, :cancelled] ->
        expected == result

      _ ->
        false
    end
  end

  def authority(action, destination, envelope) do
    c = config()

    if destination == c.receiver_id and Receiver.identity_matches?(envelope) and
         RemoteHost.allowed?(:sender, action), do: :ok, else: :deny
  end

  def unknown(envelope),
    do:
      Loom.Operation.result(envelope, :uncertain, %{
        "reason" => "No verified receiver evidence is available."
      })

  defp pinned(envelope, options) do
    c = config()
    expected = Receiver.reference(c.receiver_id, envelope)

    with {:ok, %{destination: destination}} <- Loom.Outbox.inspect(c.outbox, envelope),
         true <-
           destination == c.receiver_id and
             Map.get(options, :loom_remote_ref, expected) == expected do
      {:ok, c}
    else
      _ -> {:error, :receiver_changed}
    end
  end

  defp callbacks(c),
    do: %{
      authorize: &authority/3,
      deliver: fn action, _, envelope -> Wire.request(c, action, envelope) end,
      verify: fn action, _, envelope, result ->
        # Cancellation verification uses read-only evidence too; receiver inspection
        # permission is needed to confirm that a fence or completion actually won.
        authority(action, c.receiver_id, envelope) == :ok and
          Wire.request(c, :inspect, envelope) == {:ok, result}
      end
    }

  defp config, do: GenServer.call(__MODULE__, :config)
end
