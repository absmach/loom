# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.TransportTest do
  use ExUnit.Case, async: true

  defmodule Adapter do
    @behaviour Loom.Client.Transport
    def request(method, url, headers, body, timeout) do
      send(self(), {:request, method, url, headers, body, timeout})
      Process.get(:http_response, {:ok, 200, ~s({"ok":true})})
    end
  end

  test "all APIs use the host adapter, resolve rotating credentials and preserve commands" do
    client = %{
      url: "https://loom.test/",
      token: fn -> Process.get(:token) end,
      http_adapter: Adapter,
      timeout: 123
    }

    Process.put(:token, "first")
    command = %{"command_id" => "stable", "input" => %{"text" => "é"}}
    assert {:ok, %{"ok" => true}} = Loom.Client.submit(client, command)

    assert_receive {:request, :post, "https://loom.test/v1/runs",
                    [{"authorization", "Bearer first"}], bytes, 123}

    assert Jason.decode!(bytes) == command
    Process.put(:token, "second")
    assert {:ok, _} = Loom.Client.get(client, "run/id")

    assert_receive {:request, :get, "https://loom.test/v1/runs/run%2Fid",
                    [{"authorization", "Bearer second"}], nil, 123}

    Process.put(:http_response, {:error, :closed})

    assert {:error, %{reason: :transport_error, detail: :closed}} =
             Loom.Client.submit(client, command)

    assert_receive {:request, :post, _, _, ^bytes, _}
    refute_receive {:request, _, _, _, _, _}
  end

  test "host adapter keeps HTTP errors and rejects invalid JSON" do
    client = %{url: "https://loom.test", token: "test", http_adapter: Adapter}
    Process.put(:http_response, {:ok, 409, ~s({"error":"conflict"})})

    assert {:error, %{status: 409, response: %{"error" => "conflict"}}} =
             Loom.Client.capabilities(client)

    Process.put(:http_response, {:ok, 200, "invalid"})
    assert {:error, %{status: 200, reason: :invalid_response}} = Loom.Client.capabilities(client)
  end
end
