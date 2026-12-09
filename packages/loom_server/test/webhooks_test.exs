# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.WebhooksTest do
  # Signed third-party webhooks are verified on the raw body and published as events.
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  defmodule Policy do
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Operation do
    def execute(envelope, _), do: Loom.Operation.result(envelope, :completed, %{})
  end

  @scope %{application: "a", tenant: "t", resource: "r"}
  @context %{schema_version: 1, scope: @scope, actor: %{id: "webhooks", authority_ref: "hooks"}}
  @standard_key :crypto.strong_rand_bytes(24)

  setup do
    entry = %{module: Operation, options: %{}, effect: :read_only}
    instance = __MODULE__.Instance

    start_supervised!(
      {Loom,
       id: "webhooks-#{System.unique_integer([:positive])}",
       name: instance,
       storage: Loom.ServerTestStorage.storage(),
       authorization: %{module: Policy, options: %{}},
       operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}}
    )

    sources =
      Loom.Server.Webhooks.sources!([
        %{
          name: "stripe",
          verify: :stripe,
          secret: ["whsec_old", "whsec_test"],
          context: @context
        },
        %{name: "github", verify: :github, secret: "gh-secret", context: @context},
        %{name: "slack", verify: :slack, secret: "slack-secret", context: @context},
        %{
          name: "svix",
          verify: :standard_webhooks,
          secret: "whsec_" <> Base.encode64(@standard_key),
          context: @context
        },
        %{
          name: "shop",
          verify:
            {:hmac_sha256, header: "X-Shop-Hmac", encoding: :base64, id_header: "X-Shop-Id"},
          secret: "shop-secret",
          context: @context,
          type: "shop.order"
        }
      ])

    config =
      Loom.Server.Router.init(
        instance: instance,
        workflows: %{},
        authenticate: fn _ -> :error end,
        push: [],
        webhooks: sources
      )

    %{instance: instance, config: config}
  end

  test "a Stripe event is verified, published once and starts matching triggers", c do
    trigger(c, "stripe.checkout.session.completed", ["data", "object", "amount"], 100)
    body = ~s({"id":"evt_1","type":"checkout.session.completed","data":{"object":{"amount":100}}})
    t = now()
    signed = &("t=#{t},v1=" <> hex(hmac(&1, "#{t}." <> body)))

    assert {200, %{"event_id" => "stripe:evt_1", "type" => "stripe.checkout.session.completed"}} =
             post(c, "stripe", body, [{"stripe-signature", signed.("whsec_test")}])

    # A redelivery is accepted and starts nothing new.
    assert {200, _} = post(c, "stripe", body, [{"stripe-signature", signed.("whsec_test")}])
    assert runs(c) == 1

    assert {401, "webhook_signature_invalid"} =
             post(c, "stripe", body, [{"stripe-signature", signed.("whsec_wrong")}])

    assert {401, "webhook_signature_invalid"} =
             post(c, "stripe", body <> " ", [{"stripe-signature", signed.("whsec_test")}])

    stale = now() - 600

    assert {401, "webhook_timestamp_expired"} =
             post(c, "stripe", body, [
               {"stripe-signature",
                "t=#{stale},v1=" <> hex(hmac("whsec_test", "#{stale}." <> body))}
             ])

    assert {401, "webhook_signature_invalid"} = post(c, "stripe", body, [])
    assert {404, "not_found"} = post(c, "nope", body, [])
  end

  test "GitHub, Standard Webhooks and generic HMAC sources", c do
    trigger(c, "github.pull_request", ["action"], "opened")
    gh = ~s({"action":"opened","number":7})

    assert {200, %{"event_id" => "github:d-1", "type" => "github.pull_request"}} =
             post(c, "github", gh, [
               {"x-hub-signature-256", "sha256=" <> hex(hmac("gh-secret", gh))},
               {"x-github-event", "pull_request"},
               {"x-github-delivery", "d-1"}
             ])

    sv = ~s({"type":"invoice.paid","amount":5})
    t = now()
    sig = Base.encode64(hmac(@standard_key, "msg_1.#{t}." <> sv))

    assert {200, %{"event_id" => "svix:msg_1", "type" => "svix.invoice.paid"}} =
             post(c, "svix", sv, [
               {"webhook-id", "msg_1"},
               {"webhook-timestamp", "#{t}"},
               {"webhook-signature", "v1,bm90LWl0 v1," <> sig}
             ])

    shop = ~s([1,2])

    assert {200, %{"event_id" => "shop:o-9", "type" => "shop.order"}} =
             post(c, "shop", shop, [
               {"x-shop-hmac", Base.encode64(hmac("shop-secret", shop))},
               {"x-shop-id", "o-9"}
             ])

    assert runs(c) == 1
  end

  test "Slack challenges are answered and form-encoded interactions decoded", c do
    challenge = ~s({"type":"url_verification","challenge":"abc"})

    assert {200, %{"challenge" => "abc"}} =
             post(c, "slack", challenge, slack("#{now()}", challenge))

    trigger(c, "slack.block_actions", ["payload", "type"], "block_actions")
    form = URI.encode_query(%{"payload" => ~s({"type":"block_actions","user":"u1"})})

    assert {200, %{"type" => "slack.block_actions", "event_id" => "slack:sha256-" <> _}} =
             post(c, "slack", form, slack("#{now()}", form), "application/x-www-form-urlencoded")

    assert runs(c) == 1
  end

  test "Loom.Server accepts webhooks: sources over HTTP", c do
    server =
      start_supervised!(
        {Loom.Server,
         instance: c.instance,
         workflows: %{},
         http: [port: 0],
         authenticate: fn _ -> :error end,
         webhooks: [%{name: "github", verify: :github, secret: "gh-secret", context: @context}]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    body = ~s({"zen":"hi"})
    {:ok, _} = Application.ensure_all_started(:inets)

    headers = [
      {~c"x-hub-signature-256", ~c"sha256=" ++ String.to_charlist(hex(hmac("gh-secret", body)))},
      {~c"x-github-event", ~c"ping"},
      {~c"x-github-delivery", ~c"d-2"}
    ]

    {:ok, {{_, status, _}, _, reply}} =
      :httpc.request(
        :post,
        {~c"http://127.0.0.1:#{port}/v1/webhooks/github", headers, ~c"application/json", body},
        [],
        body_format: :binary
      )

    assert {status, Jason.decode!(reply)["type"]} == {200, "github.ping"}
  end

  defp slack(t, body),
    do: [
      {"x-slack-request-timestamp", t},
      {"x-slack-signature", "v0=" <> hex(hmac("slack-secret", "v0:#{t}:" <> body))}
    ]

  defp trigger(c, type, path, value) do
    command =
      Loom.EventTrigger.create(Loom.Testing.fixture(), "t-" <> type, "c-" <> type, type,
        filter: [Loom.EventTrigger.filter(path, value)],
        reason: "test"
      )

    {:ok, _} = Loom.create_event_trigger(c.instance, @context, command)
  end

  defp runs(c) do
    {:ok, %{workflows: rows}} = Loom.list(c.instance, @context)
    length(rows)
  end

  defp post(c, name, body, headers, type \\ "application/json") do
    conn =
      Enum.reduce(headers, conn(:post, "/v1/webhooks/" <> name, body), fn {k, v}, acc ->
        put_req_header(acc, k, v)
      end)
      |> put_req_header("content-type", type)
      |> Loom.Server.Router.call(c.config)

    reply = Jason.decode!(conn.resp_body)

    case reply do
      %{"error" => %{"code" => code}} -> {conn.status, code}
      _ -> {conn.status, reply}
    end
  end

  defp now, do: System.os_time(:second)
  defp hmac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)
  defp hex(bytes), do: Base.encode16(bytes, case: :lower)
end
