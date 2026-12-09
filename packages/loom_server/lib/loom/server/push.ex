# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Push do
  @moduledoc """
  Push endpoints: Loom invokes an HTTPS function for each remote attempt, so no
  customer process has to poll.

  Configure them on `Loom.Server` with `push:` (a list of endpoint maps) and the
  public `callback_url` functions use to reach this server:

      push: [
        %{name: "agents", url: "https://agents.example.com/api/loom",
          secret: {:env, "LOOM_PUSH_SECRET"}, context: worker_context,
          operations: [{"agent.research", "1"}], labels: %{"runtime" => "vercel"},
          build_id: "2026-11-25.1",
          max_concurrency: 16, timeout_ms: 300_000}
      ],
      callback_url: "https://loom.example.com"

  A dispatcher per endpoint acts as an ordinary remote worker with the endpoint's
  `context` (whose actor should be dedicated to it): it discovers, claims and starts
  attempts, renews their leases, and POSTs each to the endpoint, signed with the
  [Standard Webhooks](https://www.standardwebhooks.com/) scheme. The body carries
  an attempt token that authorizes only that attempt's journal, stream, status and
  completion routes until the invocation deadline. A 200 response with a completion
  completes the attempt. A request that could not be sent (connection refused, DNS
  or TLS failure) is retried for the same attempt. Any other failure is reported as
  `uncertain`, which for a journaled operation whose open calls are safe to repeat
  starts a new attempt at once and otherwise suspends the run.

  `secret` is a string (`whsec_`-prefixed base64, as Standard Webhooks tools
  generate, or raw bytes), `{:env, name}`, or a list of them while rotating: the
  first signs, all verify tokens. URLs must use HTTPS except on loopback.
  """

  @actions ~w(journal_begin journal_commit stream_emit metadata status complete)
  @token_prefix "loom-push."

  @doc false
  def endpoints!(endpoints) when is_list(endpoints) do
    normalized = Enum.map(endpoints, &endpoint!/1)
    names = Enum.map(normalized, & &1.name)
    true = length(names) == length(Enum.uniq(names))
    normalized
  end

  defp endpoint!(%{name: name, url: url, secret: secret, context: context, operations: ops} = e)
       when is_binary(name) and byte_size(name) in 1..64 and is_list(ops) and ops != [] do
    uri = URI.parse(url)
    true = uri.scheme == "https" or (uri.scheme == "http" and loopback?(uri.host))
    true = is_binary(uri.host) and is_nil(uri.userinfo)
    true = Enum.all?(ops, &match?({op, v} when is_binary(op) and is_binary(v), &1))
    labels = Map.get(e, :labels, %{})
    true = labels?(labels)
    build = Map.get(e, :build_id)
    true = is_nil(build) or (is_binary(build) and byte_size(build) in 1..256)
    max = Map.get(e, :max_concurrency, 8)
    true = is_integer(max) and max in 1..1024
    timeout = Map.get(e, :timeout_ms, 300_000)
    true = is_integer(timeout) and timeout in 1_000..3_600_000
    %{actor: %{id: actor}} = context
    true = is_binary(actor)
    allow_private = Map.get(e, :allow_private, false) or loopback?(uri.host)
    true = is_boolean(allow_private)
    cacerts = Map.get(e, :cacerts)
    true = is_nil(cacerts) or (is_list(cacerts) and Enum.all?(cacerts, &is_binary/1))
    throttle = Map.get(e, :throttle, :lost)
    true = throttle in [:lost, :not_started]

    %{
      name: name,
      url: url,
      secrets: secrets!(secret),
      context: context,
      operations: ops,
      labels: labels,
      build_id: build,
      max_concurrency: max,
      timeout_ms: timeout,
      allow_private: allow_private,
      cacerts: cacerts,
      throttle: throttle
    }
  end

  # As for worker placement: at most 16 pairs of 1..128-byte strings.
  defp labels?(labels) when is_map(labels) and map_size(labels) <= 16,
    do: Enum.all?(labels, fn {k, v} -> label?(k) and label?(v) end)

  defp labels?(_), do: false
  defp label?(b), do: is_binary(b) and byte_size(b) in 1..128

  defp loopback?(host), do: host in ["127.0.0.1", "localhost", "::1", "[::1]"]

  defp secrets!(list) when is_list(list) and list != [], do: Enum.flat_map(list, &secrets!/1)
  defp secrets!({:env, name}), do: secrets!(System.fetch_env!(name))
  defp secrets!("whsec_" <> encoded), do: [Base.decode64!(encoded)]

  defp secrets!(raw) when is_binary(raw) and byte_size(raw) >= 16, do: [raw]

  @doc false
  def start_link(listener, config, endpoints, callback_url) do
    Supervisor.start_link(
      [Supervisor.child_spec(listener, id: :listener)] ++
        Enum.map(endpoints, fn endpoint ->
          %{
            id: {:push, endpoint.name},
            start:
              {Loom.Server.Push.Dispatcher, :start_link,
               [%{instance: config.instance, endpoint: endpoint, callback_url: callback_url}]}
          }
        end),
      strategy: :one_for_one
    )
  end

  @doc "The listener of a `Loom.Server` child, whether or not it supervises push endpoints."
  def listener(server) do
    case Supervisor.which_children(server) |> List.keyfind(:listener, 0) do
      {:listener, pid, _, _} -> pid
      nil -> server
    end
  catch
    :exit, _ -> server
  end

  @doc """
  Invocation counters per endpoint: `results` by class (`completed`, `accepted`,
  `throttled`, `not_sent`, `lost`), `in_flight`, and total latency of answered
  invocations (`latency_ms` over `timed`). Counters reset when the server restarts.
  """
  def stats(server) do
    for {{:push, name}, pid, _, _} <- Supervisor.which_children(server), is_pid(pid), into: %{} do
      {name, GenServer.call(pid, :stats)}
    end
  catch
    :exit, _ -> %{}
  end

  @doc """
  `stats/1` as Prometheus text: `loom_push_invocations_total{endpoint,result}`,
  `loom_push_in_flight{endpoint}` and `loom_push_invocation_seconds_sum`/`_count`.
  Labels are configured endpoint names only. The host owns the scrape endpoint.
  """
  def prometheus(server) do
    stats = stats(server)

    lines =
      ["# TYPE loom_push_invocations_total counter"] ++
        for(
          {name, s} <- stats,
          {result, n} <- Enum.sort(s.results),
          do: ~s(loom_push_invocations_total{endpoint="#{name}",result="#{result}"} #{n})
        ) ++
        ["# TYPE loom_push_in_flight gauge"] ++
        for({name, s} <- stats, do: ~s(loom_push_in_flight{endpoint="#{name}"} #{s.in_flight})) ++
        ["# TYPE loom_push_invocation_seconds summary"] ++
        Enum.flat_map(stats, fn {name, s} ->
          [
            ~s(loom_push_invocation_seconds_sum{endpoint="#{name}"} #{s.latency_ms / 1000}),
            ~s(loom_push_invocation_seconds_count{endpoint="#{name}"} #{s.timed})
          ]
        end)

    Enum.join(lines, "\n") <> "\n"
  end

  ## Signing

  @doc "Standard Webhooks headers for `body`, signed with the endpoint's first secret."
  def headers(endpoint, id, body, now_s \\ System.os_time(:second)) do
    timestamp = Integer.to_string(now_s)
    [secret | _] = endpoint.secrets
    signature = :crypto.mac(:hmac, :sha256, secret, [id, ".", timestamp, ".", body])

    [
      {"webhook-id", id},
      {"webhook-timestamp", timestamp},
      {"webhook-signature", "v1," <> Base.encode64(signature)}
    ]
  end

  ## Attempt tokens

  @doc false
  def mint(endpoint, %{"workflow_id" => w, "attempt_id" => a, "claim_id" => c}, expires_ms) do
    payload =
      Jason.encode!(%{"e" => endpoint.name, "w" => w, "a" => a, "c" => c, "x" => expires_ms})
      |> Base.url_encode64(padding: false)

    [secret | _] = endpoint.secrets
    @token_prefix <> payload <> "." <> mac(secret, payload)
  end

  defp mac(secret, payload) do
    key = :crypto.mac(:hmac, :sha256, secret, "loom-push-token-v1")
    :crypto.mac(:hmac, :sha256, key, payload) |> Base.url_encode64(padding: false)
  end

  @doc false
  # A worker principal bound to one attempt; `permit/3` restricts what it may call.
  def authenticate(endpoints, @token_prefix <> token) do
    with [payload, signature] <- String.split(token, "."),
         {:ok, json} <- Base.url_decode64(payload, padding: false),
         {:ok, %{"e" => name, "w" => w, "a" => a, "c" => c, "x" => expires}} <- Jason.decode(json),
         %{} = endpoint <- Enum.find(endpoints, &(&1.name == name)),
         true <- Enum.any?(endpoint.secrets, &:crypto.hash_equals(mac(&1, payload), signature)),
         true <- is_integer(expires) and System.os_time(:millisecond) < expires do
      {:ok,
       %{
         context: endpoint.context,
         workflows: [],
         roles: [:worker],
         push_attempt: %{"workflow_id" => w, "attempt_id" => a, "claim_id" => c}
       }}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  def authenticate(_, _), do: :error

  @doc false
  def permit(%{push_attempt: identity}, action, body) do
    if action in @actions and not Map.has_key?(body, "scope") and
         Map.take(body, ["workflow_id", "attempt_id", "claim_id"]) == identity,
       do: :ok,
       else: {:error, %{code: :forbidden}}
  end

  def permit(_, _, _), do: :ok
end
