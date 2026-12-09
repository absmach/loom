# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Webhooks do
  @moduledoc """
  Inbound webhooks: third-party services POST to `/v1/webhooks/:name`, Loom checks
  the provider's signature on the raw body and publishes the body as an event, so
  event triggers, `waitForEvent`, `cancel_on` and batching work on it.

  Configure sources on `Loom.Server` with `webhooks:`:

      webhooks: [
        %{name: "stripe", verify: :stripe, secret: {:env, "STRIPE_WEBHOOK_SECRET"},
          context: stripe_context},
        %{name: "github", verify: :github, secret: {:env, "GITHUB_WEBHOOK_SECRET"},
          context: github_context},
        %{name: "shop", verify: {:hmac_sha256, header: "x-shopify-hmac-sha256", encoding: :base64},
          secret: {:env, "SHOPIFY_SECRET"}, context: shop_context, type: "shop.order"}
      ]

  `verify` is one of:

    * `:stripe`: the `Stripe-Signature` header (`t=…,v1=…`) over `t.body`.
    * `:github`: `X-Hub-Signature-256` (`sha256=…`) over the body.
    * `:slack`: `X-Slack-Signature` (`v0=…`) over `v0:timestamp:body`. Loom answers
      Slack's `url_verification` challenge itself.
    * `:standard_webhooks`: the [Standard Webhooks](https://www.standardwebhooks.com/)
      headers (`webhook-id`, `webhook-timestamp`, `webhook-signature`), as sent by
      Svix-based providers and by Loom's own push endpoints. Its secret is
      `whsec_`-prefixed base64.
    * `{:hmac_sha256, header: name, encoding: :hex | :base64, prefix: "sha256="}`: an
      HMAC-SHA256 of the body in one header. `id_header:` names a header that
      carries the delivery ID.

  `secret` is a string, `{:env, name}`, or a list of them while rotating (any one
  verifies). Signatures carrying a timestamp must be within `tolerance_s` (default
  300) of now. `context` is the trusted context events are published with; give it
  a dedicated actor with `publish_event` authority in the event triggers' scope.

  The event's `type` is `type:` when given, otherwise derived: `stripe.<type>`,
  `github.<X-GitHub-Event>`, `slack.<type>` (the Events API event's type, an
  interaction's type, or `slack.command` for a slash command), and `<name>.<type>`
  (or `<name>`) for the others. Its ID is `<name>:<delivery ID>` (Stripe's event `id`, GitHub's
  `X-GitHub-Delivery`, Slack's `event_id`, `webhook-id`), so a redelivery is not
  published twice; without a delivery ID it is a hash of the body. The payload is
  the JSON body (a non-object is wrapped as `{"data": …}`). Form-encoded bodies are
  decoded into string fields, and a `payload` field holding JSON is decoded too, as
  Slack sends interactions.

  Raw bodies are limited to `max_bytes` (default 256 KiB, at most 1 MiB), and the
  decoded payload, like any event's, to 64 KiB (`payload_limit_exceeded`). Loom
  answers 200 once the event is published or was already published, 401 for a
  missing or wrong signature (`webhook_signature_invalid`) or a stale timestamp
  (`webhook_timestamp_expired`), 404 for an unknown source, and otherwise as
  `POST /v1/events` would.
  """

  @kinds [:stripe, :github, :slack, :standard_webhooks]

  @doc false
  def sources!(sources) when is_list(sources) do
    normalized = Enum.map(sources, &source!/1)
    names = Enum.map(normalized, & &1.name)
    true = length(names) == length(Enum.uniq(names))
    Map.new(normalized, &{&1.name, &1})
  end

  defp source!(
         %{name: name, verify: verify, secret: secret, context: %{actor: %{id: actor}} = context} =
           s
       )
       when is_binary(name) and is_binary(actor) do
    true = Regex.match?(~r/\A[a-z0-9][a-z0-9_.-]{0,63}\z/, name)
    verify = verify!(verify)
    type = Map.get(s, :type, :auto)
    true = type == :auto or (is_binary(type) and byte_size(type) in 1..256)
    tolerance = Map.get(s, :tolerance_s, 300)
    true = is_integer(tolerance) and tolerance in 1..86_400
    max = Map.get(s, :max_bytes, 262_144)
    true = is_integer(max) and max in 1..1_048_576

    %{
      name: name,
      verify: verify,
      secrets: Enum.map(List.wrap(secret), &secret!(verify, &1)),
      context: context,
      type: type,
      tolerance_s: tolerance,
      max_bytes: max
    }
  end

  defp verify!(kind) when kind in @kinds, do: kind

  defp verify!({:hmac_sha256, options}) do
    options = Map.new(options)
    header = Map.fetch!(options, :header)
    true = is_binary(header) and header != ""
    encoding = Map.get(options, :encoding, :hex)
    true = encoding in [:hex, :base64]
    prefix = Map.get(options, :prefix, "")
    true = is_binary(prefix)
    id_header = Map.get(options, :id_header)
    true = is_nil(id_header) or is_binary(id_header)

    {:hmac_sha256,
     %{
       header: String.downcase(header),
       encoding: encoding,
       prefix: prefix,
       id_header: id_header && String.downcase(id_header)
     }}
  end

  defp secret!(verify, {:env, name}), do: secret!(verify, System.fetch_env!(name))
  defp secret!(:standard_webhooks, "whsec_" <> encoded), do: Base.decode64!(encoded)

  defp secret!(kind, raw) when kind != :standard_webhooks and is_binary(raw) and raw != "",
    do: raw

  @doc false
  # Verify and publish one delivery. Returns {status, body}.
  def receive(instance, sources, name, conn) do
    with {:ok, source} <- Map.fetch(sources, name) |> found(),
         {:ok, raw, conn} <- read(conn, source.max_bytes),
         headers = Map.new(conn.req_headers),
         :ok <- verify(source.verify, source, headers, raw),
         {:ok, payload} <- decode(headers["content-type"], raw) do
      case challenge(source.verify, payload) do
        {:ok, reply} -> {:reply, 200, reply}
        :none -> publish(instance, source, headers, raw, payload)
      end
    end
  end

  defp found({:ok, source}), do: {:ok, source}
  defp found(:error), do: {:error, :not_found}

  defp read(conn, max) do
    case Plug.Conn.read_body(conn, length: max, read_length: max, read_timeout: 5_000) do
      {:ok, raw, conn} when byte_size(raw) <= max -> {:ok, raw, conn}
      {:error, _} -> {:error, :invalid_request}
      _ -> {:error, :request_too_large}
    end
  end

  defp verify(:stripe, s, headers, raw) do
    parts = parts(headers["stripe-signature"])

    case for({"t", t} <- parts, do: t) do
      [t] ->
        with :ok <- fresh(t, s) do
          signatures = for {"v1", sig} <- parts, do: sig
          any_match(s.secrets, signatures, &hex(hmac(&1, t <> "." <> raw)))
        end

      _ ->
        {:error, :webhook_signature_invalid}
    end
  end

  defp verify(:github, s, headers, raw) do
    case headers["x-hub-signature-256"] do
      "sha256=" <> sig -> any_match(s.secrets, [sig], &hex(hmac(&1, raw)))
      _ -> {:error, :webhook_signature_invalid}
    end
  end

  defp verify(:slack, s, headers, raw) do
    t = headers["x-slack-request-timestamp"]

    with :ok <- fresh(t, s),
         "v0=" <> sig <- headers["x-slack-signature"] || "" do
      any_match(s.secrets, [sig], &hex(hmac(&1, "v0:" <> t <> ":" <> raw)))
    else
      {:error, _} = error -> error
      _ -> {:error, :webhook_signature_invalid}
    end
  end

  defp verify(:standard_webhooks, s, headers, raw) do
    {id, t} = {headers["webhook-id"], headers["webhook-timestamp"]}

    signatures =
      for "v1," <> sig <- String.split(headers["webhook-signature"] || "", " ", trim: true),
          do: sig

    with true <- is_binary(id) || {:error, :webhook_signature_invalid},
         :ok <- fresh(t, s),
         do: any_match(s.secrets, signatures, &Base.encode64(hmac(&1, "#{id}.#{t}.#{raw}")))
  end

  defp verify({:hmac_sha256, o}, s, headers, raw) do
    case headers[o.header] do
      value when is_binary(value) ->
        if String.starts_with?(value, o.prefix) do
          sig = binary_part(value, byte_size(o.prefix), byte_size(value) - byte_size(o.prefix))
          encode = if o.encoding == :hex, do: &hex/1, else: &Base.encode64/1
          any_match(s.secrets, [sig], &encode.(hmac(&1, raw)))
        else
          {:error, :webhook_signature_invalid}
        end

      _ ->
        {:error, :webhook_signature_invalid}
    end
  end

  # `t=…,v1=…,v1=…` as {key, value} string pairs.
  defp parts(nil), do: []

  defp parts(header) do
    for part <- String.split(header, ",", trim: true),
        [k, v] <- [String.split(String.trim(part), "=", parts: 2)],
        do: {k, v}
  end

  defp fresh(t, s) do
    case is_binary(t) && Integer.parse(t) do
      {seconds, ""} ->
        if abs(System.os_time(:second) - seconds) <= s.tolerance_s,
          do: :ok,
          else: {:error, :webhook_timestamp_expired}

      _ ->
        {:error, :webhook_signature_invalid}
    end
  end

  # Constant-time comparison against every listed secret.
  defp any_match(secrets, signatures, expected) do
    matched =
      for secret <- secrets, sig <- signatures, reduce: false do
        acc -> Plug.Crypto.secure_compare(expected.(secret), sig) or acc
      end

    if matched, do: :ok, else: {:error, :webhook_signature_invalid}
  end

  defp hmac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)
  defp hex(bytes), do: Base.encode16(bytes, case: :lower)

  defp decode(content_type, raw) do
    case content_type |> to_string() |> String.split(";") |> hd() |> String.trim() do
      "application/x-www-form-urlencoded" ->
        fields = URI.decode_query(raw)

        {:ok,
         case Jason.decode(Map.get(fields, "payload", "")) do
           {:ok, value} -> Map.put(fields, "payload", value)
           _ -> fields
         end}

      _ ->
        case Jason.decode(raw) do
          {:ok, value} when is_map(value) -> {:ok, value}
          {:ok, value} -> {:ok, %{"data" => value}}
          _ -> {:error, :invalid_request}
        end
    end
  end

  defp challenge(:slack, %{"type" => "url_verification", "challenge" => c}) when is_binary(c),
    do: {:ok, %{challenge: c}}

  defp challenge(_, _), do: :none

  defp publish(instance, source, headers, raw, payload) do
    id = event_id(source, delivery(source.verify, headers, payload), raw)

    with {:ok, type} <- type(source, headers, payload),
         {:ok, native} <- Loom.Server.Command.input(payload),
         {:ok, _} <-
           Loom.publish_event(instance, source.context, %{
             event_id: id,
             type: type,
             payload: native
           }) do
      {:reply, 200, %{schema_version: 1, received: true, event_id: id, type: type}}
    end
  end

  defp delivery(:stripe, _, %{"id" => id}), do: id
  defp delivery(:github, h, _), do: h["x-github-delivery"]
  defp delivery(:slack, _, %{"event_id" => id}), do: id
  defp delivery(:standard_webhooks, h, _), do: h["webhook-id"]
  defp delivery({:hmac_sha256, %{id_header: header}}, h, _) when is_binary(header), do: h[header]
  defp delivery(_, _, _), do: nil

  defp event_id(source, id, raw) do
    candidate =
      if is_binary(id) and id != "" and String.valid?(id),
        do: id,
        else: "sha256-" <> hex(:crypto.hash(:sha256, raw))

    full = source.name <> ":" <> candidate

    if byte_size(full) <= 256,
      do: full,
      else: source.name <> ":sha256-" <> hex(:crypto.hash(:sha256, candidate))
  end

  defp type(%{type: type}, _, _) when is_binary(type), do: {:ok, type}

  defp type(source, headers, payload) do
    derived =
      case {source.verify, payload} do
        {:stripe, %{"type" => t}} -> "stripe." <> to_string(t)
        {:github, _} -> "github." <> (headers["x-github-event"] || "unknown")
        {:slack, %{"event" => %{"type" => t}}} -> "slack." <> to_string(t)
        {:slack, %{"payload" => %{"type" => t}}} -> "slack." <> to_string(t)
        {:slack, %{"type" => t}} -> "slack." <> to_string(t)
        {:slack, %{"command" => _}} -> "slack.command"
        {:slack, _} -> "slack.unknown"
        {_, %{"type" => t}} when is_binary(t) -> source.name <> "." <> t
        _ -> source.name
      end

    if byte_size(derived) <= 256 and String.valid?(derived),
      do: {:ok, derived},
      else: {:error, :invalid_request}
  end
end
