# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomAlertsTest do
  # Built-in alert channels against a local HTTP receiver: Slack, PagerDuty and a
  # signed webhook, email through a host function, routing, and retries that do
  # not repeat channels that already received a notification.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Operation do
    @behaviour Loom.Operation
    def execute(envelope, _) do
      case envelope.input["workflow"]["mode"] do
        "fail" -> Loom.Operation.result(envelope, :failed, %{"secret" => "do-not-leak"})
        _ -> Loom.Operation.result(envelope, :completed, %{"secret" => "do-not-leak"})
      end
    end
  end

  defmodule Mailer do
    def deliver(message) do
      send(:persistent_term.get(:loom_alerts_test), {:email, message})
      :ok
    end
  end

  # One request per connection: report it to the test, answer per path.
  defmodule Receiver do
    def start(owner) do
      {:ok, socket} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(socket)
      spawn_link(fn -> loop(socket, owner) end)
      port
    end

    defp loop(socket, owner) do
      {:ok, client} = :gen_tcp.accept(socket)
      {:ok, request} = read(client, "")
      [head, body] = String.split(request, "\r\n\r\n", parts: 2)
      [line | header_lines] = String.split(head, "\r\n")
      [_, path, _] = String.split(line, " ")

      headers =
        Map.new(header_lines, fn h ->
          [k, v] = String.split(h, ": ", parts: 2)
          {String.downcase(k), v}
        end)

      status =
        if :ets.update_counter(:loom_alerts_fail, path, -1, {path, 0}) >= 0, do: 500, else: 200

      send(owner, {:http, path, headers, body})

      :gen_tcp.send(
        client,
        "HTTP/1.1 #{status} X\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
      )

      :gen_tcp.close(client)
      loop(socket, owner)
    end

    defp read(client, acc) do
      case String.split(acc, "\r\n\r\n", parts: 2) do
        [head, body] ->
          length =
            Regex.run(~r/content-length: (\d+)/i, head, capture: :all_but_first)
            |> then(fn [n] -> String.to_integer(n) end)

          if byte_size(body) >= length, do: {:ok, acc}, else: more(client, acc)

        _ ->
          more(client, acc)
      end
    end

    defp more(client, acc) do
      {:ok, data} = :gen_tcp.recv(client, 0, 5_000)
      read(client, acc <> data)
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "alerts"},
    actor: %{id: "user", authority_ref: "grant"}
  }
  @secret :crypto.strong_rand_bytes(24)

  setup do
    :persistent_term.put(:loom_alerts_test, self())
    :ets.new(:loom_alerts_fail, [:named_table, :public])
    port = Receiver.start(self())
    base = "http://127.0.0.1:#{port}"

    notification =
      Loom.Alerts.notification(
        types: [:run_failed, :run_completed],
        dashboard_url: "https://ops.example.com/loom",
        retry_delay_ms: 20,
        channels: %{
          "team" => %{kind: :slack, webhook_url: base <> "/slack"},
          "oncall" => %{kind: :pagerduty, routing_key: "pd-key", url: base <> "/pagerduty"},
          "audit" => %{
            kind: :webhook,
            url: base <> "/audit",
            secret: "whsec_" <> Base.encode64(@secret)
          },
          "mail" => %{kind: :email, to: ["ops@example.com"], deliver: {Mailer, :deliver}}
        },
        routes: [
          %{types: [:run_failed], names: ["draft-*"], channels: ["team", "oncall", "mail"]},
          %{types: [:run_completed], tags: ["customer:acme"], channels: ["oncall"]},
          %{channels: ["audit"]}
        ]
      )

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"fixture.draft", "1"} => %{module: Operation, options: %{}, effect: :read_only},
           {"fixture.review", "1"} => %{module: Operation, options: %{}, effect: :read_only}
         },
         notification: notification}
      )

    %{i: i}
  end

  defp submit(i, id, mode, tags) do
    command =
      Loom.Workflow.submission(Loom.Testing.fixture(), id, id, %{"mode" => mode}, tags: tags)

    {:ok, %{workflow_id: run}} = Loom.submit(i, @context, command)
    run
  end

  test "a failed run reaches every routed channel once, signed and linked", %{i: i} do
    # The audit webhook fails once: the retry must not post to Slack again.
    :ets.insert(:loom_alerts_fail, {"/audit", 1})
    run = submit(i, "alerts-fail", "fail", ["customer:acme"])

    assert_receive {:http, "/slack", _, slack}, 5_000
    slack = :json.decode(slack)
    assert slack["text"] =~ "Run failed: draft-review (alerts-fail)"
    assert hd(slack["blocks"])["text"]["text"] =~ "https://ops.example.com/loom/runs/#{run}"
    assert List.last(slack["blocks"])["elements"] |> hd() |> Map.get("text") =~ "step `draft`"

    assert_receive {:http, "/pagerduty", _, pd}, 5_000
    pd = :json.decode(pd)

    assert %{
             "event_action" => "trigger",
             "dedup_key" => "loom:" <> ^run,
             "routing_key" => "pd-key"
           } = pd

    assert pd["payload"]["severity"] == "error" and
             pd["payload"]["custom_details"]["step"] == "draft"

    assert_receive {:email, %{to: ["ops@example.com"], subject: "Run failed: " <> _, text: text}},
                   5_000

    assert text =~ "Tags: customer:acme" and text =~ "/runs/#{run}"

    # The webhook failed first, then arrived signed as a Standard Webhook.
    assert_receive {:http, "/audit", _, _}, 5_000
    assert_receive {:http, "/audit", headers, body}, 5_000

    expected =
      Base.encode64(
        :crypto.mac(
          :hmac,
          :sha256,
          @secret,
          "#{headers["webhook-id"]}.#{headers["webhook-timestamp"]}.#{body}"
        )
      )

    assert headers["webhook-signature"] == "v1," <> expected

    assert %{
             "type" => "loom.notification",
             "data" => %{"type" => "run_failed", "workflow_id" => ^run}
           } =
             :json.decode(body)

    refute body =~ "do-not-leak"
    refute_receive {:http, "/slack", _, _}, 300
    refute_receive {:http, "/pagerduty", _, _}, 100
  end

  test "a build rollback is an incident of its own" do
    base = "http://127.0.0.1:#{Receiver.start(self())}"

    %{adapter_options: options} =
      Loom.Alerts.notification(
        types: [:build_rolled_back],
        channels: %{
          "team" => %{kind: :slack, webhook_url: base <> "/slack"},
          "oncall" => %{kind: :pagerduty, routing_key: "pd-key", url: base <> "/pagerduty"}
        }
      )

    package = %{
      notification_id: "ntf-rollback",
      type: :build_rolled_back,
      instance_id: "i",
      scope: @context.scope,
      workflow_id: "wf-tipped",
      host_run_id: "h",
      name: "orders",
      definition_version: "1",
      workflow_status: :failed,
      workflow_revision: 3,
      step_id: nil,
      tags: [],
      actor_id: "user",
      at_unix_ms: 1,
      attempt: 1,
      worker_build: %{
        build: "v2",
        percent: 10,
        completed: 7,
        failed: 3,
        started_at_unix_ms: 1,
        rolled_back_at_unix_ms: 99
      }
    }

    assert :ok = Loom.Alerts.notify(package, options)
    assert_receive {:http, "/slack", _, slack}, 5_000

    assert :json.decode(slack)["text"] =~
             "Worker build v2 rolled back: 3 of 10 ramped runs failed"

    assert_receive {:http, "/pagerduty", _, pd}, 5_000

    assert %{"event_action" => "trigger", "dedup_key" => "loom:build:v2:99"} = :json.decode(pd)
  end

  test "routes select channels by type, name and tags", %{i: i} do
    run = submit(i, "alerts-ok", "ok", ["customer:acme"])
    {:ok, _} = Loom.Testing.await_status(i, @context, run, :waiting_for_approval, timeout: 5_000)

    # Completion is not reached here (the fixture waits for approval), so check matching directly.
    package = %{type: :run_completed, name: "draft-review", tags: ["customer:acme"]}
    route = fn opts -> Map.merge(%{types: :all, names: :all, tags: :any}, opts) end

    assert Loom.Alerts.matches?(
             route.(%{types: [:run_completed], tags: ["customer:acme"]}),
             package
           )

    refute Loom.Alerts.matches?(route.(%{tags: ["customer:other"]}), package)
    assert Loom.Alerts.matches?(route.(%{names: ["draft-*"]}), package)
    refute Loom.Alerts.matches?(route.(%{names: ["draft"]}), package)
    refute Loom.Alerts.matches?(route.(%{types: [:run_failed]}), package)
  end

  test "misconfigured channels and routes fail at boot" do
    base = [types: [:run_failed]]
    slack = %{kind: :slack, webhook_url: "https://hooks.slack.com/x"}

    assert_raise ArgumentError, fn ->
      Loom.Alerts.notification(
        base ++ [channels: %{"a" => %{slack | webhook_url: "http://example.com"}}]
      )
    end

    assert_raise ArgumentError, fn ->
      Loom.Alerts.notification(base ++ [channels: %{"a" => slack}, routes: [%{channels: ["b"]}]])
    end

    assert_raise ArgumentError, fn ->
      Loom.Alerts.notification(base ++ [channels: %{"a" => %{kind: :sms}}])
    end

    assert %{adapter: Loom.Alerts, timeout_ms: 7_000} =
             Loom.Alerts.notification(base ++ [channels: %{"a" => slack}])
  end
end
