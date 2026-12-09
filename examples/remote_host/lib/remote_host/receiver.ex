# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule RemoteHost.Receiver do
  @moduledoc "Host-owned receiver: a durable PostgreSQL mutation boundary and loopback request authentication."
  use GenServer
  alias RemoteHost.Wire

  def start_link(options), do: GenServer.start_link(__MODULE__, options, name: __MODULE__)
  def endpoint, do: GenServer.call(__MODULE__, :endpoint)

  @impl true
  def init(options) do
    secret = Keyword.fetch!(options, :secret)
    true = is_binary(secret) and byte_size(secret) == 32
    # Load the fixed protocol atoms before safe external-term decoding.
    {:module, Loom.Operation} = Code.ensure_loaded(Loom.Operation)
    {:ok, _} = Loom.Workflow.validate(RemoteHost.definition())
    pool = Keyword.fetch!(options, :pool)
    true = RemoteHost.Database.ready?(pool)
    {:ok, effects} = Loom.Effects.open_receiver({:postgres, pool, "remote-host-receipts"}, 4096)
    {:ok, receiver_id} = Loom.Effects.receiver_identity(effects)

    config = %{
      secret: secret,
      receiver_id: receiver_id,
      effects: effects,
      pool: pool,
      reply_filter: Keyword.get(options, :reply_filter, fn _, _ -> true end)
    }

    {:ok, socket} =
      :gen_tcp.listen(
        Keyword.get(options, :port, 0),
        Wire.options() ++ [ip: {127, 0, 0, 1}, backlog: 16]
      )

    {:ok, {_, port}} = :inet.sockname(socket)

    {:ok, acceptor} =
      Task.Supervisor.start_child(RemoteHost.Connections, fn -> accept(socket, config) end)

    monitor = Process.monitor(acceptor)

    {:ok,
     %{socket: socket, port: port, receiver_id: receiver_id, acceptor: acceptor, monitor: monitor}}
  end

  @impl true
  def handle_call(:endpoint, _, state),
    do: {:reply, Map.take(state, [:port, :receiver_id]), state}

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{monitor: ref} = state),
    do: {:stop, :acceptor_stopped, state}

  @impl true
  def terminate(_, state) do
    :gen_tcp.close(state.socket)
    if Process.alive?(state.acceptor), do: Process.exit(state.acceptor, :kill)
  end

  defp accept(listener, config) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        case Task.Supervisor.start_child(RemoteHost.Connections, fn ->
               receive do: ({:socket, accepted} -> serve(accepted, config))
             end) do
          {:ok, pid} ->
            :ok = :gen_tcp.controlling_process(socket, pid)
            send(pid, {:socket, socket})

          _ ->
            :gen_tcp.close(socket)
        end

        accept(listener, config)

      {:error, :closed} ->
        :ok
    end
  end

  defp serve(socket, config) do
    try do
      with {:ok, frame} <- :gen_tcp.recv(socket, 0, 1_000),
           {:ok, {:request, 1, receiver_id, nonce, action, envelope}} <-
             Wire.decode(frame, config.secret),
           true <-
             receiver_id == config.receiver_id and is_binary(nonce) and byte_size(nonce) == 16 do
        result = perform(config, action, envelope)
        reply = {:response, 1, receiver_id, nonce, action, :crypto.hash(:sha256, frame), result}

        if config.reply_filter.(action, result),
          do: :gen_tcp.send(socket, Wire.encode(reply, config.secret))
      end
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    after
      :gen_tcp.close(socket)
    end
  end

  defp perform(config, :health, request) do
    if request == %{instance_id: "remote-host", scope: RemoteHost.context().scope} and
         RemoteHost.allowed?(:receiver, :health) do
      {:ok,
       %{
         executor_id: config.receiver_id,
         name: "Authenticated example receiver",
         scope: RemoteHost.context().scope,
         observed_at_unix_ms: System.os_time(:millisecond),
         health:
           if(
             RemoteHost.Database.ready?(config.pool) and
               Loom.Effects.receiver_identity(config.effects) == {:ok, config.receiver_id},
             do: :healthy,
             else: :unhealthy
           )
       }}
    else
      {:error, :forbidden}
    end
  end

  defp perform(config, action, envelope) do
    if permitted?(action, envelope) do
      result =
        case action do
          :deliver ->
            with {:ok, %{outcome: :running}} <- Loom.Effects.accept(config.effects, envelope) do
              Loom.Effects.complete(config.effects, envelope, fn tx ->
                RemoteHost.Database.commit(tx, envelope)
              end)
            end

          :inspect ->
            Loom.Effects.inspect(config.effects, envelope)

          :fence ->
            Loom.Effects.fence(config.effects, envelope)
        end

      case result do
        {:ok, receipt} ->
          receipt = Map.put(receipt, :remote_ref, reference(config.receiver_id, envelope))

          receipt =
            if receipt.outcome in [:completed, :cancelled],
              do: Map.put(receipt, :usage_microunits, 0),
              else: receipt

          {:ok, receipt}

        error ->
          error
      end
    else
      {:error, :forbidden}
    end
  end

  def permitted?(action, envelope) do
    action in [:deliver, :inspect, :fence] and identity_matches?(envelope) and
      RemoteHost.allowed?(:receiver, action)
  end

  def identity_matches?(envelope) do
    is_map(envelope) and
      Map.take(envelope, [:instance_id, :scope, :operation, :operation_version, :effect]) == %{
        instance_id: "remote-host",
        scope: RemoteHost.context().scope,
        operation: "remote.write",
        operation_version: "1",
        effect: :idempotent_mutation
      }
  end

  def reference(receiver_id, envelope) do
    identity = Map.take(envelope, [:instance_id, :scope, :operation_id, :generation])

    receiver_id <>
      ":" <>
      Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(identity, [:deterministic])),
        case: :lower
      )
  end
end
