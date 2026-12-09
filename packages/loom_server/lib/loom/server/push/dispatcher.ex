# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Push.Dispatcher do
  @moduledoc false
  # One push endpoint's worker: discover, claim and start attempts through the
  # worker protocol, invoke the endpoint per attempt, renew leases while the
  # request is open, and complete the attempt from the response.
  use GenServer
  require Logger
  alias Loom.Server.{Push, Workers}

  @poll_ms 500
  @heartbeat_ms 10_000
  @connect_ms 5_000
  @max_response 131_072
  @await_ms 500

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init(%{endpoint: endpoint} = args) do
    {:ok, tasks} = Task.Supervisor.start_link()
    [supervisor | _] = Process.get(:"$ancestors")
    send(self(), :poll)
    send(self(), :presence)
    Process.send_after(self(), :heartbeat, @poll_ms)

    {:ok,
     Map.merge(args, %{
       tasks: tasks,
       supervisor: supervisor,
       inflight: %{},
       instance_name: "push:#{endpoint.name}@#{node()}",
       stats: %{results: %{}, latency_ms: 0, timed: 0},
       presence_session: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false),
       presence_sequence: 1
     })}
  end

  @impl true
  def handle_call(:stats, _, s),
    do: {:reply, Map.put(s.stats, :in_flight, map_size(s.inflight)), s}

  @impl true
  def handle_info(:poll, s) do
    s = if map_size(s.inflight) < s.endpoint.max_concurrency, do: discover(s), else: s
    Process.send_after(self(), :poll, @poll_ms)
    {:noreply, s}
  end

  # Each attempt renews at most every 10 s and at least three times per lease Loom
  # granted it (`lease_ms`), so short operation leases are honoured.
  def handle_info(:heartbeat, s) do
    now = System.monotonic_time(:millisecond)

    inflight =
      Map.new(s.inflight, fn
        {id, %{next_beat: due} = a} when due <= now ->
          sequence = a.sequence + 1
          _ = worker(s, "heartbeat", Map.put(a.identity, "sequence", sequence))
          {id, %{a | sequence: sequence, next_beat: now + a.beat_every}}

        entry ->
          entry
      end)

    Process.send_after(self(), :heartbeat, @poll_ms)
    {:noreply, %{s | inflight: inflight}}
  end

  # Presence puts the endpoint in the worker inventory like any worker. Dispatchers
  # for one endpoint on several nodes share its actor: one holds the row at a time.
  def handle_info(:presence, s) do
    command = %{
      "session_id" => s.presence_session,
      "sequence" => s.presence_sequence,
      "operations" =>
        Enum.map(s.endpoint.operations, fn {op, v} -> %{"operation" => op, "version" => v} end),
      "max_concurrency" => s.endpoint.max_concurrency,
      "active" => min(map_size(s.inflight), s.endpoint.max_concurrency)
    }

    Process.send_after(self(), :presence, @heartbeat_ms)

    case worker(s, "presence", command) do
      {:ok, _} -> {:noreply, %{s | presence_sequence: s.presence_sequence + 1}}
      _ -> {:noreply, s}
    end
  end

  def handle_info({:invoke, id}, s) do
    case Map.fetch(s.inflight, id) do
      {:ok, attempt} -> {:noreply, invoke(s, id, attempt)}
      :error -> {:noreply, s}
    end
  end

  def handle_info({:await, id}, s) do
    case Map.fetch(s.inflight, id) do
      {:ok, %{ref: :accepted} = attempt} ->
        case worker(s, "status", attempt.identity) do
          {:ok, %{completion_recorded: true}} ->
            {:noreply, %{s | inflight: Map.delete(s.inflight, id)}}

          _ ->
            if System.os_time(:millisecond) > attempt.token_expires do
              reason = "no_completion_after_accepted"

              {:noreply,
               done(
                 s,
                 id,
                 attempt,
                 Map.put(lost(reason), "push", evidence(s, attempt, "lost", 202, reason))
               )}
            else
              Process.send_after(self(), {:await, id}, @await_ms)
              {:noreply, s}
            end
        end

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({ref, result}, s) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finished(s, ref, result)}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, s),
    do: {:noreply, finished(s, ref, {:lost, "invoker_exit: " <> inspect(reason, limit: 5)})}

  def handle_info(_, s), do: {:noreply, s}

  defp discover(s) do
    body =
      %{
        "operations" =>
          Enum.map(s.endpoint.operations, fn {op, v} -> %{"operation" => op, "version" => v} end),
        "limit" => 32,
        "labels" => s.endpoint.labels,
        "worker_instance" => s.instance_name
      }
      |> with_build(s)

    case worker(s, "discover", body) do
      {:ok, %{attempts: attempts}} ->
        Enum.reduce(attempts, s, fn item, acc ->
          if map_size(acc.inflight) < acc.endpoint.max_concurrency and
               not Map.has_key?(acc.inflight, item.attempt_id),
             do: claim(acc, item),
             else: acc
        end)

      _ ->
        s
    end
  end

  defp renew_every(lease_ms) when is_integer(lease_ms) and lease_ms > 0,
    do: max(500, min(@heartbeat_ms, div(lease_ms, 3)))

  defp renew_every(_), do: @heartbeat_ms

  # A versioned endpoint reports its build (worker versioning).
  defp with_build(body, %{endpoint: %{build_id: build}}) when is_binary(build),
    do: Map.put(body, "build_id", build)

  defp with_build(body, _), do: body

  defp claim(s, item) do
    identity = %{
      "workflow_id" => item.workflow_id,
      "attempt_id" => item.attempt_id,
      "claim_id" => "push-" <> item.attempt_id
    }

    placement =
      with_build(%{"labels" => s.endpoint.labels, "worker_instance" => s.instance_name}, s)

    with {:ok, %{envelope: envelope, lease_until_unix_ms: lease} = claimed} <-
           worker(s, "claim", Map.merge(identity, placement)),
         {:ok, _} <- worker(s, "start", identity) do
      beat_every = renew_every(Map.get(claimed, :lease_ms))

      attempt = %{
        beat_every: beat_every,
        next_beat: System.monotonic_time(:millisecond) + beat_every,
        identity: identity,
        envelope:
          envelope |> Loom.Server.Router.json_value() |> Jason.encode!() |> Jason.decode!(),
        lease: lease,
        sequence: 0,
        tries: 0,
        ref: nil,
        token_expires: 0,
        sent_at: 0
      }

      invoke(
        %{s | inflight: Map.put(s.inflight, item.attempt_id, attempt)},
        item.attempt_id,
        attempt
      )
    else
      _ -> s
    end
  end

  defp invoke(s, id, attempt) do
    now = System.os_time(:millisecond)
    deadline = min(attempt.envelope["deadline_unix_ms"], now + s.endpoint.timeout_ms)
    token_expires = deadline + 30_000
    token = Push.mint(s.endpoint, attempt.identity, token_expires)

    body =
      Jason.encode!(%{
        "schema_version" => 1,
        "endpoint" => s.endpoint.name,
        "identity" => attempt.identity,
        "envelope" => attempt.envelope,
        "token" => token,
        "callback_url" => callback_url(s),
        "deadline_unix_ms" => deadline,
        "invocation" => attempt.tries + 1
      })

    webhook_id = "#{id}.#{attempt.tries + 1}"
    headers = Push.headers(s.endpoint, webhook_id, body)
    endpoint = s.endpoint
    timeout = max(deadline - now, 1)

    task = Task.Supervisor.async_nolink(s.tasks, fn -> post(endpoint, headers, body, timeout) end)

    attempt = %{
      attempt
      | ref: task.ref,
        tries: attempt.tries + 1,
        token_expires: token_expires,
        sent_at: System.monotonic_time(:millisecond)
    }

    %{s | inflight: Map.put(s.inflight, id, attempt)}
  end

  defp finished(s, ref, result) do
    case Enum.find(s.inflight, fn {_, a} -> a.ref == ref end) do
      nil ->
        s

      {id, attempt} ->
        elapsed = System.monotonic_time(:millisecond) - attempt.sent_at
        s = count(s, result, elapsed)
        attempt = Map.put(attempt, :elapsed, elapsed)

        case result do
          {:not_sent, reason} ->
            retry(s, id, attempt, reason)

          {:throttled, delay} ->
            retry(s, id, attempt, "throttled", delay)

          :accepted ->
            await_completion(s, id, attempt)

          {:completion, completion} ->
            done(
              s,
              id,
              attempt,
              Map.put(completion, "push", evidence(s, attempt, "completed", 200, nil))
            )

          {:lost, reason} ->
            status =
              case reason do
                "http_status_" <> code -> String.to_integer(code)
                _ -> nil
              end

            done(
              s,
              id,
              attempt,
              Map.put(lost(reason), "push", evidence(s, attempt, "lost", status, reason))
            )
        end
    end
  end

  # Nothing reached the endpoint, so the same attempt is invoked again until its deadline.
  defp retry(s, id, attempt, reason, delay \\ nil) do
    delay = delay || min(500 * Integer.pow(2, min(attempt.tries - 1, 6)), 30_000)

    if System.os_time(:millisecond) + delay < attempt.envelope["deadline_unix_ms"] - 1_000 do
      Logger.debug("push endpoint #{s.endpoint.name} unreachable: #{reason}")
      Process.send_after(self(), {:invoke, id}, delay)
      %{s | inflight: Map.put(s.inflight, id, %{attempt | ref: nil})}
    else
      done(s, id, attempt, %{
        "outcome" => "failed",
        "output" => %{"reason" => "endpoint_unreachable"},
        "receipt_ref" => "loom:push:unreachable",
        "retryable" => false,
        "push" => evidence(s, attempt, "unreachable", nil, reason)
      })
    end
  end

  # 202: the function completes the attempt itself with its token. Keep the lease
  # until it does, or report a lost worker once that token has expired.
  defp await_completion(s, id, attempt) do
    Process.send_after(self(), {:await, id}, @await_ms)
    %{s | inflight: Map.put(s.inflight, id, %{attempt | ref: :accepted})}
  end

  defp count(s, result, elapsed) do
    class =
      case result do
        {:completion, _} -> :completed
        :accepted -> :accepted
        {:throttled, _} -> :throttled
        {:not_sent, _} -> :not_sent
        {:lost, _} -> :lost
      end

    stats = %{s.stats | results: Map.update(s.stats.results, class, 1, &(&1 + 1))}

    timed =
      if class == :not_sent,
        do: stats,
        else: %{stats | latency_ms: stats.latency_ms + elapsed, timed: stats.timed + 1}

    %{s | stats: timed}
  end

  defp done(s, id, attempt, completion) do
    case worker(s, "complete", Map.merge(completion, attempt.identity)) do
      {:ok, _} ->
        :ok

      {:error, %{code: :invalid_request}} ->
        _ = worker(s, "complete", Map.merge(lost("invalid_completion"), attempt.identity))

      error ->
        Logger.warning(
          "push endpoint #{s.endpoint.name} completion for #{id} failed: #{inspect(error, limit: 5)}"
        )
    end

    %{s | inflight: Map.delete(s.inflight, id)}
  end

  # Recorded with the attempt: how the endpoint answered its last invocation.
  defp evidence(s, attempt, result, status, error),
    do: %{
      "endpoint" => s.endpoint.name,
      "invocations" => attempt.tries,
      "result" => result,
      "status" => status,
      "latency_ms" => max(Map.get(attempt, :elapsed, 0), 0),
      "error" => error && String.slice(error, 0, 200)
    }

  defp lost(reason),
    do: %{
      "outcome" => "uncertain",
      "output" => %{"reason" => "executor_failed", "detail" => String.slice(reason, 0, 200)},
      "receipt_ref" => "loom:push:lost"
    }

  defp worker(s, action, body), do: Workers.request(s.instance, s.endpoint.context, action, body)

  defp callback_url(%{callback_url: url}) when is_binary(url), do: url

  defp callback_url(s) do
    {:ok, {ip, port}} = ThousandIsland.listener_info(Push.listener(s.supervisor))
    host = if tuple_size(ip) == 8, do: "[#{:inet.ntoa(ip)}]", else: to_string(:inet.ntoa(ip))
    "http://#{host}:#{port}"
  end

  ## The invocation runs in a task: never raises, returns a classified result.

  @doc false
  def post(endpoint, headers, body, timeout) do
    uri = URI.parse(endpoint.url)
    deadline = System.monotonic_time(:millisecond) + timeout

    case address(uri.host, endpoint) do
      {:ok, ip} -> send_request(endpoint, uri, ip, headers, body, timeout, deadline)
      {:error, reason} -> {:not_sent, reason}
    end
  rescue
    error -> {:lost, "invoker: " <> Exception.message(error)}
  end

  # Resolve once and connect to that address, so DNS cannot change it after the
  # check; TLS still verifies the certificate against the configured host name.
  defp send_request(endpoint, %URI{} = uri, ip, headers, body, timeout, deadline) do
    literal = if tuple_size(ip) == 8, do: "[#{:inet.ntoa(ip)}]", else: to_string(:inet.ntoa(ip))
    url = URI.to_string(%URI{uri | host: literal})

    host =
      if uri.port == URI.default_port(uri.scheme), do: uri.host, else: "#{uri.host}:#{uri.port}"

    request =
      {String.to_charlist(url),
       Enum.map([{"host", host}, {"user-agent", "loom-push/1"} | headers], fn {k, v} ->
         {String.to_charlist(k), String.to_charlist(v)}
       end), ~c"application/json", body}

    ssl =
      [
        verify: :verify_peer,
        cacerts: endpoint.cacerts || :public_key.cacerts_get(),
        depth: 4,
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ] ++
        if ip_literal?(uri.host),
          do: [],
          else: [server_name_indication: String.to_charlist(uri.host)]

    options = [
      timeout: timeout,
      connect_timeout: min(@connect_ms, timeout),
      autoredirect: false,
      ssl: ssl
    ]

    {:ok, ref} =
      :httpc.request(:post, request, options,
        sync: false,
        stream: :self,
        body_format: :binary,
        # Bounds every response, including non-200 bodies that are not streamed.
        max_body_size: @max_response
      )

    receive_response(ref, endpoint, deadline, [], 0)
  end

  defp receive_response(ref, endpoint, deadline, acc, size) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:http, {^ref, :stream_start, _headers}} ->
        receive_response(ref, endpoint, deadline, acc, size)

      {:http, {^ref, :stream, chunk}} when size + byte_size(chunk) > @max_response ->
        :httpc.cancel_request(ref)
        {:lost, "response_too_large"}

      {:http, {^ref, :stream, chunk}} ->
        receive_response(ref, endpoint, deadline, [acc, chunk], size + byte_size(chunk))

      {:http, {^ref, :stream_end, _headers}} ->
        completion(IO.iodata_to_binary(acc))

      {:http, {^ref, {{_, status, _}, headers, _body}}} ->
        status(status, headers, endpoint)

      {:http, {^ref, {:error, {:failed_connect, _}}}} ->
        {:not_sent, "failed_connect"}

      {:http, {^ref, {:error, :body_too_big}}} ->
        {:lost, "response_too_large"}

      {:http, {^ref, {:error, reason}}} ->
        {:lost, "transport: " <> inspect(reason, limit: 3)}
    after
      remaining ->
        :httpc.cancel_request(ref)
        {:lost, "timeout"}
    end
  end

  # 200 streams; every other status arrives whole.
  defp status(202, _, _), do: :accepted

  defp status(code, headers, %{throttle: :not_started}) when code in [429, 503],
    do: {:throttled, retry_after(headers)}

  defp status(code, _, _), do: {:lost, "http_status_#{code}"}

  defp retry_after(headers) do
    with {_, value} <- List.keyfind(headers, ~c"retry-after", 0),
         {seconds, ""} <- Integer.parse(to_string(value)) do
      min(max(seconds, 1), 60) * 1000
    else
      _ -> 5_000
    end
  end

  defp address(host, endpoint) do
    candidates =
      case :inet.parse_address(String.to_charlist(String.trim(host, "[") |> String.trim("]"))) do
        {:ok, ip} ->
          [ip]

        {:error, _} ->
          for family <- [:inet, :inet6],
              {:ok, ips} <- [:inet.getaddrs(String.to_charlist(host), family)],
              ip <- ips,
              do: ip
      end

    case {candidates, Enum.find(candidates, &(endpoint.allow_private or public?(&1)))} do
      {[], _} -> {:error, "dns"}
      {_, nil} -> {:error, "private_address"}
      {_, ip} -> {:ok, ip}
    end
  end

  defp ip_literal?(host),
    do:
      match?(
        {:ok, _},
        :inet.parse_address(String.to_charlist(String.trim(host, "[") |> String.trim("]")))
      )

  @doc false
  # Addresses a push endpoint may reach without `allow_private`.
  def public?({a, b, _, _} = ip) when tuple_size(ip) == 4 do
    not (a in [0, 10, 127] or a >= 224 or (a == 100 and b in 64..127) or
           (a == 169 and b == 254) or (a == 172 and b in 16..31) or (a == 192 and b == 168) or
           (a == 192 and b == 0) or (a == 198 and b in 18..19))
  end

  def public?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}),
    do: public?({div(hi, 256), rem(hi, 256), div(lo, 256), rem(lo, 256)})

  def public?({a, _, _, _, _, _, _, _} = ip) do
    not (ip in [{0, 0, 0, 0, 0, 0, 0, 0}, {0, 0, 0, 0, 0, 0, 0, 1}] or
           Bitwise.band(a, 0xFE00) == 0xFC00 or Bitwise.band(a, 0xFFC0) == 0xFE80 or
           Bitwise.band(a, 0xFF00) == 0xFF00)
  end

  @fields ~w(outcome output receipt_ref usage_microunits retryable retry_after_ms)

  defp completion(response) do
    case Jason.decode(response) do
      {:ok, %{"outcome" => _} = c} ->
        if Map.keys(c) -- @fields == [], do: {:completion, c}, else: {:lost, "invalid_completion"}

      _ ->
        {:lost, "invalid_completion"}
    end
  end
end
