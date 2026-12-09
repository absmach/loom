# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.SubscriptionTransportTest do
  use ExUnit.Case, async: false

  defmodule Fixture do
    import Plug.Conn
    def init(options), do: options

    def call(conn, %{table: table, owner: owner}) do
      n = :ets.update_counter(table, :count, 1, {:count, 0})
      [{:mode, mode}] = :ets.lookup(table, :mode)
      send(owner, {:request, conn.method, n, conn.query_string})

      cond do
        mode == :temporary and n <= 2 ->
          conn
          |> put_resp_header("retry-after", "1")
          |> send_resp(503, ~s({"error":{"code":"unavailable"}}))

        mode == :unavailable ->
          send_resp(conn, 503, ~s({"error":{"code":"unavailable"}}))

        mode == :redirect ->
          conn |> put_resp_header("location", "/elsewhere") |> send_resp(302, "")

        mode == :block ->
          Process.sleep(2000)
          send_resp(conn, 200, "")

        true ->
          body =
            case mode do
              :truncated -> "id: 1\nevent: test\ndata: {\"sequence\":1,\"type\":\"test\"}\n\n"
              :oversized -> ":" <> String.duplicate("x", 1_048_577) <> "\n\n"
              :regression -> page(0)
              _ -> page(1)
            end

          conn |> put_resp_content_type("text/event-stream") |> send_resp(200, body)
      end
    end

    defp page(sequence),
      do:
        "id: #{sequence}\nevent: test\ndata: {\"sequence\":#{sequence},\"type\":\"test\"}\n\nevent: loom_page\ndata: {\"schema_version\":1,\"next_cursor\":#{sequence},\"has_more\":false}\n\n"
  end

  setup do
    table = :ets.new(:transport, [:public])
    :ets.insert(table, {:mode, :temporary})

    server =
      start_supervised!(
        {Bandit, plug: {Fixture, %{table: table, owner: self()}}, ip: {127, 0, 0, 1}, port: 0}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{client: %{url: "http://127.0.0.1:#{port}", token: "fixture", timeout: 500}, table: table}
  end

  test "temporary failures reconnect at the original cursor and stop fetching until ack", t do
    {:ok, sub} = Loom.Client.subscribe(t.client, "fixture", retry_min: 10, retry_max: 20)
    assert_receive {:loom_subscription_retry, ^sub, %{attempt: 1, delay_ms: 10}}, 2000
    assert_receive {:loom_subscription_retry, ^sub, %{attempt: 2, delay_ms: 20}}, 2000
    assert_receive {:loom_events, ^sub, [_], 1}, 2000

    for n <- 1..3 do
      assert_receive {:request, "GET", ^n, "after_sequence=0&limit=100"}
    end

    refute_receive {:request, _, _, _}, 60
    Loom.Client.Subscription.stop(sub)
  end

  test "retry bounds, invalid streams and redirects stop without a cursor acknowledgement", t do
    for {mode, reason} <- [
          truncated: :invalid_response,
          regression: :invalid_response,
          oversized: :response_too_large,
          redirect: :invalid_response
        ] do
      :ets.insert(t.table, {:mode, mode})
      {:ok, sub} = Loom.Client.subscribe(t.client, "fixture", max_retries: 0)
      assert_receive {:loom_subscription_error, ^sub, %{reason: ^reason}}, 2000
      refute_received {:loom_events, ^sub, _, _}
    end

    :ets.insert(t.table, {:mode, :unavailable})
    {:ok, sub} = Loom.Client.subscribe(t.client, "fixture", max_retries: 1, retry_min: 10)
    assert_receive {:loom_subscription_retry, ^sub, %{attempt: 1}}, 2000
    assert_receive {:loom_subscription_error, ^sub, %{status: 503}}, 2000
    refute_receive {:loom_subscription_retry, ^sub, _}, 50
  end

  test "cancellation and subscriber death stop an in-flight request promptly", t do
    :ets.insert(t.table, {:mode, :block})
    owner = spawn(fn -> receive do: (:stop -> :ok) end)
    {:ok, sub} = Loom.Client.subscribe(t.client, "fixture", subscriber: owner)
    ref = Process.monitor(sub)
    assert_receive {:request, "GET", _, _}, 2000
    send(owner, :stop)
    assert_receive {:DOWN, ^ref, :process, ^sub, :normal}, 500
    {:ok, next} = Loom.Client.subscribe(t.client, "fixture")
    assert_receive {:request, "GET", _, _}, 2000
    assert :ok = Loom.Client.Subscription.stop(next)
    refute_receive {:loom_subscription_retry, ^next, _}, 100
  end

  test "command transport never follows Retry-After or redirects", t do
    :ets.insert(t.table, {:mode, :temporary})
    assert {:error, %{status: 503}} = Loom.Client.cancel(t.client, "fixture", %{})
    assert_receive {:request, "POST", 1, _}
    refute_receive {:request, "POST", _, _}, 1100
    :ets.insert(t.table, {:mode, :redirect})
    assert {:error, %{status: 302}} = Loom.Client.cancel(t.client, "fixture", %{})
    refute_receive {:request, "GET", _, _}, 50
  end
end
