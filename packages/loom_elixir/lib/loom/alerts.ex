# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Alerts do
  @moduledoc """
  Built-in alert channels for workflow notifications: Slack, PagerDuty, signed
  webhooks and email through the host's mailer, routed by notification type,
  definition name and run tags.

      notification:
        Loom.Alerts.notification(
          types: [:run_failed, :run_suspended, :approval_needed, :run_completed],
          dashboard_url: "https://ops.example.com/loom",
          channels: %{
            "oncall" => %{kind: :pagerduty, routing_key: System.fetch_env!("PD_KEY")},
            "team" => %{kind: :slack, webhook_url: System.fetch_env!("SLACK_HOOK")},
            "audit" => %{kind: :webhook, url: "https://audit.example.com/loom", secret: "whsec_..."},
            "mail" => %{kind: :email, to: ["ops@example.com"], deliver: {MyApp.Mailer, :deliver_alert}}
          },
          routes: [
            %{types: [:run_failed, :run_suspended], names: ["billing-*"], channels: ["oncall", "team"]},
            %{types: [:approval_needed], tags: ["customer:acme"], channels: ["team", "mail"]},
            %{channels: ["audit"]}
          ]
        )

  Notifications are recorded with the run transition that causes them and
  delivered at least once with retries (`Loom.Notifier`). A route matches when the
  notification's type is in its `types` (default all), the run's definition name
  matches one of its `names` (exact, or a prefix ending in `*`; default all), and
  the run has one of its `tags` (default any); every channel of every matching
  route receives it once. Without `routes`, every channel receives every type.
  When one channel fails the delivery is retried, and channels that already
  received it are skipped (a node restart in between may repeat one).

  Messages carry the run's name, `host_run_id`, status, failing or waiting step,
  tags and a link to `dashboard_url`; never inputs, outputs or receipts.

  Channels:

    * `:slack` - `webhook_url` of a Slack incoming webhook.
    * `:pagerduty` - `routing_key` of a PagerDuty Events v2 integration. Failed and
      suspended runs, approvals and budget blocks trigger an incident keyed by the
      run (`severity` `:error` or `:warning`); a later completion, cancellation or
      rejection resolves it, if routed to the channel.
    * `:webhook` - `url` and a Standard Webhooks `secret` (`whsec_` + base64): the
      notification as JSON, signed with `webhook-id`, `webhook-timestamp` and
      `webhook-signature`, so receivers verify it like any Standard Webhook.
    * `:email` - `to` addresses and `deliver: {module, function}`, called with
      `%{to:, subject:, text:}`; send it with your mailer (Swoosh, Bamboo) and
      return `:ok` or `{:error, reason}`.

  URLs must be HTTPS (loopback HTTP is accepted for tests); `timeout_ms` (default
  5,000) bounds each request.
  """
  @behaviour Loom.Notifier
  require Logger

  @types ~w(run_failed run_suspended run_completed run_cancelled run_rejected approval_needed budget_blocked run_stalled circuit_opened build_rolled_back)a
  @pagerduty "https://events.pagerduty.com/v2/enqueue"

  @doc """
  The instance's `notification:` configuration with these channels and routes,
  validated now so a misconfiguration fails at boot. Options: `types` (required),
  `channels`, `routes`, `dashboard_url`, `timeout_ms`, and the delivery options of
  `Loom.Notifier` (`max_attempts`, `retry_delay_ms`, `poll_ms`).
  """
  def notification(options) do
    options = Map.new(options)
    types = Map.fetch!(options, :types)
    true = is_list(types) and types != [] and Enum.all?(types, &(&1 in @types))

    channels =
      Map.new(Map.fetch!(options, :channels), fn {name, c} ->
        {to_string(name), channel!(name, c)}
      end)

    true = map_size(channels) > 0
    routes = Enum.map(Map.get(options, :routes, [%{}]), &route!(&1, channels))

    http_timeout = Map.get(options, :timeout_ms, 5_000)
    true = is_integer(http_timeout) and http_timeout in 100..25_000

    adapter_options = %{
      channels: channels,
      routes: routes,
      dashboard_url: url!(Map.get(options, :dashboard_url), true),
      http_timeout_ms: http_timeout
    }

    # Channels are delivered in parallel, so one call takes about one request.
    options
    |> Map.take([:max_attempts, :retry_delay_ms, :poll_ms, :stalled])
    |> Map.merge(%{
      types: types,
      adapter: __MODULE__,
      adapter_options: adapter_options,
      timeout_ms: http_timeout + 2_000
    })
  end

  defp channel!(name, %{kind: :slack} = c),
    do: %{kind: :slack, name: to_string(name), url: url!(c.webhook_url)}

  defp channel!(name, %{kind: :pagerduty} = c) do
    true = is_binary(c.routing_key) and byte_size(c.routing_key) in 1..256

    %{
      kind: :pagerduty,
      name: to_string(name),
      routing_key: c.routing_key,
      url: url!(Map.get(c, :url, @pagerduty))
    }
  end

  defp channel!(name, %{kind: :webhook, secret: "whsec_" <> encoded} = c),
    do: %{
      kind: :webhook,
      name: to_string(name),
      url: url!(c.url),
      secret: Base.decode64!(encoded)
    }

  defp channel!(name, %{kind: :email, to: [_ | _] = to, deliver: {m, f}})
       when is_atom(m) and is_atom(f),
       do: %{kind: :email, name: to_string(name), to: to, deliver: {m, f}}

  defp channel!(name, c),
    do:
      raise(
        ArgumentError,
        "invalid alert channel #{inspect(name)}: #{inspect(Map.drop(c, [:secret, :routing_key, :webhook_url]))}"
      )

  defp route!(route, channels) do
    route = Map.new(route)
    names = Map.get(route, :channels, Map.keys(channels)) |> Enum.map(&to_string/1)
    unknown = names -- Map.keys(channels)

    if unknown != [],
      do: raise(ArgumentError, "alert route names unknown channels: #{inspect(unknown)}")

    types = Map.get(route, :types, :all)
    true = types == :all or Enum.all?(types, &(&1 in @types))

    %{
      types: types,
      names: Map.get(route, :names, :all),
      tags: Map.get(route, :tags, :any),
      channels: names
    }
  end

  defp url!(url, optional \\ false)
  defp url!(nil, true), do: nil

  defp url!(url, _optional) do
    uri = URI.parse(url)
    loopback = uri.host in ["localhost", "127.0.0.1"]

    unless uri.scheme == "https" or (uri.scheme == "http" and loopback),
      do: raise(ArgumentError, "alert URLs must be https")

    url
  end

  @impl true
  def notify(package, options) do
    channels =
      for route <- options.routes,
          matches?(route, package),
          name <- route.channels,
          uniq: true,
          do: Map.fetch!(options.channels, name)

    pending =
      Enum.reject(channels, &:loom_alert_ledger.delivered({package.notification_id, &1.name}))

    failed =
      pending
      |> Task.async_stream(&{&1.name, deliver(&1, package, options)},
        timeout: options.http_timeout_ms + 1_000,
        on_timeout: :kill_task,
        ordered: false
      )
      |> Enum.flat_map(fn
        {:ok, {_, :ok}} ->
          []

        {:ok, {name, reason}} ->
          # The channel and reason only: never the payload or a credential.
          Logger.warning("Loom alert to #{name} failed: #{inspect(reason)}; it will be retried")
          [name]

        {:exit, _} ->
          Logger.warning("Loom alert delivery timed out; it will be retried")
          [:timeout]
      end)

    case failed do
      [] -> :ok
      _ -> {:error, {:alert_channels_failed, failed}}
    end
  end

  defp deliver(channel, package, options) do
    result =
      try do
        send_to(channel, package, options)
      rescue
        e -> {:error, {:alert_delivery_failed, e.__struct__}}
      catch
        :exit, _ -> {:error, :alert_delivery_failed}
      end

    if result == :ok, do: :loom_alert_ledger.record({package.notification_id, channel.name})
    result
  end

  @doc false
  def matches?(route, package) do
    (route.types == :all or package.type in route.types) and
      (route.names == :all or Enum.any?(route.names, &name?(&1, package.name))) and
      (route.tags == :any or Enum.any?(route.tags, &(&1 in Map.get(package, :tags, []))))
  end

  defp name?(pattern, name) do
    case String.split_at(pattern, -1) do
      {prefix, "*"} -> String.starts_with?(name, prefix)
      _ -> pattern == name
    end
  end

  # Messages ---------------------------------------------------------------

  @doc false
  def title(p) do
    run = if p.host_run_id in [nil, :null], do: p.name, else: "#{p.name} (#{p.host_run_id})"

    case p.type do
      :run_failed -> "Run failed: #{run}"
      :run_suspended -> "Run suspended, needs a decision: #{run}"
      :run_completed -> "Run completed: #{run}"
      :run_cancelled -> "Run cancelled: #{run}"
      :run_rejected -> "Run rejected: #{run}"
      :approval_needed -> "Approval needed: #{run}"
      :budget_blocked -> "Budget blocked: #{run}"
      :run_stalled -> "Run stalled, #{stall_text(p)}: #{run}"
      :circuit_opened -> "Circuit breaker #{circuit_name(p)} opened after failures of #{run}"
      :build_rolled_back -> "Worker build #{rolled_back(p)}, last failure: #{run}"
    end
  end

  defp stall_text(%{stall: %{reason: reason, since_unix_ms: since}} = p) do
    waited = duration(p.at_unix_ms - since)

    case reason do
      :approval -> "waiting #{waited} for approval"
      :signal -> "waiting #{waited} for a signal or message"
      :run -> "active for #{waited}"
    end
  end

  defp stall_text(_), do: "no progress"

  defp circuit_name(%{circuit_breaker: %{name: name}}), do: name
  defp circuit_name(_), do: "(unknown)"

  defp rolled_back(%{worker_build: %{build: build, failed: failed, completed: completed}}),
    do: "#{build} rolled back: #{failed} of #{failed + completed} ramped runs failed"

  defp rolled_back(_), do: "(unknown) rolled back"

  # A rollback is an incident of its own, not part of the run that tipped it.
  defp dedup_key(%{type: :build_rolled_back, worker_build: %{build: build}} = p),
    do:
      "loom:build:" <>
        build <> ":" <> Integer.to_string(p.worker_build[:rolled_back_at_unix_ms] || 0)

  defp dedup_key(p), do: "loom:" <> p.workflow_id

  defp duration(ms) when ms >= 86_400_000,
    do: "#{div(ms, 86_400_000)}d #{div(rem(ms, 86_400_000), 3_600_000)}h"

  defp duration(ms) when ms >= 3_600_000,
    do: "#{div(ms, 3_600_000)}h #{div(rem(ms, 3_600_000), 60_000)}m"

  defp duration(ms) when ms >= 60_000, do: "#{div(ms, 60_000)}m"
  defp duration(ms), do: "#{div(max(ms, 0), 1000)}s"

  @doc false
  def lines(p, options) do
    [
      if(step?(p), do: "Step: #{p.step_id}"),
      "Definition: #{p.name} v#{p.definition_version}",
      if(Map.get(p, :tags, []) != [], do: "Tags: #{Enum.join(p.tags, ", ")}"),
      "Run: #{p.workflow_id}",
      if(link(p, options), do: link(p, options))
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp step?(p), do: p.step_id not in [nil, :null]

  defp link(%{workflow_id: id}, %{dashboard_url: base}) when is_binary(base),
    do: String.trim_trailing(base, "/") <> "/runs/" <> URI.encode(id, &URI.char_unreserved?/1)

  defp link(_, _), do: nil

  defp send_to(%{kind: :slack, url: url}, p, options) do
    context =
      Enum.reject([if(step?(p), do: "step `#{p.step_id}`"), "`#{p.workflow_id}`"], &is_nil/1)

    body = %{
      text: title(p),
      blocks: [
        %{type: "section", text: %{type: "mrkdwn", text: slack_title(p, options)}},
        %{type: "context", elements: [%{type: "mrkdwn", text: Enum.join(context, " · ")}]}
      ]
    }

    post(url, [], body, options)
  end

  defp send_to(%{kind: :pagerduty} = c, p, options) do
    action =
      if p.type in [:run_completed, :run_cancelled, :run_rejected], do: "resolve", else: "trigger"

    severity = if p.type in [:run_failed, :run_suspended], do: "error", else: "warning"

    body =
      %{routing_key: c.routing_key, event_action: action, dedup_key: dedup_key(p)}
      |> then(fn b ->
        if action == "trigger" do
          Map.merge(b, %{
            payload: %{
              summary: title(p),
              source: "loom/#{p.instance_id}",
              severity: severity,
              component: p.name,
              custom_details: details(p, options)
            },
            links:
              if(link(p, options),
                do: [%{href: link(p, options), text: "Open in Loom"}],
                else: []
              )
          })
        else
          b
        end
      end)

    post(c.url, [], body, options)
  end

  defp send_to(%{kind: :webhook} = c, p, options) do
    body = %{type: "loom.notification", data: Map.put(json_safe(p), :url, link(p, options))}
    encoded = encode(body)
    timestamp = Integer.to_string(System.os_time(:second))

    signature =
      Base.encode64(
        :crypto.mac(:hmac, :sha256, c.secret, "#{p.notification_id}.#{timestamp}.#{encoded}")
      )

    headers = [
      {"webhook-id", p.notification_id},
      {"webhook-timestamp", timestamp},
      {"webhook-signature", "v1," <> signature}
    ]

    post(c.url, headers, encoded, options)
  end

  defp send_to(%{kind: :email, to: to, deliver: {m, f}}, p, options) do
    case apply(m, f, [
           %{to: to, subject: title(p), text: Enum.join([title(p), "" | lines(p, options)], "\n")}
         ]) do
      :ok -> :ok
      {:ok, _} -> :ok
      other -> {:error, {:email, other}}
    end
  end

  defp slack_title(p, options) do
    case link(p, options) do
      nil -> "*#{escape(title(p))}*"
      url -> "*<#{url}|#{escape(title(p))}>*"
    end
  end

  # Slack mrkdwn control characters.
  defp escape(text),
    do:
      text
      |> String.replace("&", "&amp;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")

  defp details(p, options) do
    %{
      "definition" => "#{p.name} v#{p.definition_version}",
      "run" => p.workflow_id,
      "host_run_id" => if(p.host_run_id == :null, do: nil, else: p.host_run_id),
      "step" => if(step?(p), do: p.step_id),
      "tags" => Map.get(p, :tags, []),
      "url" => link(p, options)
    }
    |> Map.reject(fn {_, v} -> v in [nil, []] end)
  end

  defp json_safe(p), do: Map.new(p, fn {k, v} -> {k, if(v == :null, do: nil, else: v)} end)

  # OTP's encoder writes atoms as strings and `:null` as null.
  defp encode(value), do: value |> nulls() |> :json.encode() |> IO.iodata_to_binary()
  defp nulls(nil), do: :null
  defp nulls(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, nulls(v)} end)
  defp nulls(list) when is_list(list), do: Enum.map(list, &nulls/1)
  defp nulls(v), do: v

  defp post(url, headers, body, options) do
    encoded = if is_binary(body), do: body, else: encode(body)
    timeout = Map.get(options, :http_timeout_ms, 5_000)
    uri = URI.parse(url)

    ssl =
      if uri.scheme == "https",
        do: [
          verify: :verify_peer,
          cacerts: :public_key.cacerts_get(),
          depth: 4,
          server_name_indication: String.to_charlist(uri.host),
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ],
        else: []

    request =
      {String.to_charlist(url),
       Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end),
       ~c"application/json", encoded}

    case :httpc.request(
           :post,
           request,
           [timeout: timeout, connect_timeout: timeout, autoredirect: false, ssl: ssl],
           body_format: :binary
         ) do
      {:ok, {{_, status, _}, _, _}} when status in 200..299 -> :ok
      {:ok, {{_, status, _}, _, _}} -> {:error, {:http_status, status}}
      {:error, _} -> {:error, :unreachable}
    end
  end
end
