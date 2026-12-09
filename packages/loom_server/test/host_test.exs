# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.HostTest do
  use ExUnit.Case, async: false
  @moduletag :postgres

  test "packaged host closes HTTP and instance when its runtime pool is lost" do
    {:postgres, %{config: config}} = Loom.ServerTestStorage.storage()

    host =
      start_supervised!(
        {Loom.Server.Host,
         [
           pool_name: :host_test_pool,
           postgres: config,
           instance: [
             id: "host-test-#{System.unique_integer([:positive])}",
             name: __MODULE__.Instance,
             authorization: %{module: __MODULE__, options: %{}},
             operations: %{}
           ],
           server: [http: [port: 0], workflows: %{}, authenticate: fn _ -> :error end]
         ]}
      )

    {:http, listener, _, _} = List.keyfind(Supervisor.which_children(host), :http, 0)
    {:ok, {_, port}} = ThousandIsland.listener_info(listener)
    monitor = Process.monitor(host)
    {:postgres, pool} = Loom.Server.Host.Storage.backend(:host_test_pool)
    # The monitored host can remove the pool while the fault injector is removing it.
    # Both receipts mean removal; assert the actual listener/instance shutdown below.
    assert Loom.Postgres.stop_pool(pool) in [:ok, {:error, :not_found}]
    assert_receive {:DOWN, ^monitor, :process, ^host, _}, 5_000
    refute Process.alive?(listener)
    assert Process.whereis(__MODULE__.Instance) == nil
    assert {:error, _} = :gen_tcp.connect(~c"127.0.0.1", port, [], 1000)
  end

  def authorize(_, _, _, _), do: :deny
end
