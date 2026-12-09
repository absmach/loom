# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.HATest do
  use ExUnit.Case, async: false

  def authorize(_, _, _, _), do: :deny

  test "candidate stays inspectable during stalled startup and kills its helper on parent death" do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

    {:ok, {_, port}} = :inet.sockname(listener)

    test_owner = self()

    socket_owner =
      spawn_link(fn ->
        case :gen_tcp.accept(listener) do
          {:ok, socket} ->
            send(test_owner, :connected)

            receive do
              :close -> :gen_tcp.close(socket)
            end

          {:error, :closed} ->
            :ok
        end
      end)

    options = [
      pool_name: :ha_test_pool,
      postgres: %{
        host: "127.0.0.1",
        port: port,
        database: "fixture",
        username: "fixture",
        password: "do-not-log-this-test-secret",
        tls: :local,
        connect_timeout_ms: 1000
      },
      instance: [
        id: "candidate-test",
        name: __MODULE__.Instance,
        remote: %{recovery: :reattach},
        operations: %{},
        authorization: %{module: __MODULE__, options: %{}}
      ],
      server: [http: [port: 0], workflows: %{}, authenticate: fn _ -> :error end]
    ]

    {:ok, candidate} = Loom.Server.HA.start_link(options)
    Process.unlink(candidate)

    try do
      assert %{state: :starting} = Loom.Server.HA.status(candidate)
      %{runner: runner} = :sys.get_state(candidate)
      assert is_pid(runner)
      assert_receive :connected, 2000
      refute inspect(:sys.get_status(candidate)) =~ "do-not-log-this-test-secret"
      ref = Process.monitor(runner)
      Process.exit(candidate, :kill)
      assert_receive {:DOWN, ^ref, :process, ^runner, _}, 2000
      assert Process.whereis(:ha_test_pool) == nil
    after
      if Process.alive?(candidate), do: GenServer.stop(candidate)
      send(socket_owner, :close)
      :gen_tcp.close(listener)
    end
  end
end
