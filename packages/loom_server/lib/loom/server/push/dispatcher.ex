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

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init(%{endpoint: endpoint} = args) do
    {:ok, tasks} = Task.Supervisor.start_link()
    [supervisor | _] = Process.get(:"$ancestors")
    send(self(), :poll)
    Process.send_after(self(), :heartbeat, @heartbeat_ms)

    {:ok,
     Map.merge(args, %{
       tasks: tasks,
       supervisor: supervisor,
       inflight: %{},
       instance_name: "push:#{endpoint.name}@#{node()}"
     })}
  end

  @impl true
  def handle_info(:poll, s) do
    s = if map_size(s.inflight) < s.endpoint.max_concurrency, do: discover(s), else: s
    Process.send_after(self(), :poll, @poll_ms)
    {:noreply, s}
  end

  def handle_info(:heartbeat, s) do
    inflight =
      Map.new(s.inflight, fn {id, a} ->
        sequence = a.sequence + 1
        _ = worker(s, "heartbeat", Map.put(a.identity, "sequence", sequence))
        {id, %{a | sequence: sequence}}
      end)

    Process.send_after(self(), :heartbeat, @heartbeat_ms)
    {:noreply, %{s | inflight: inflight}}
  end

  def handle_info({:invoke, id}, s) do
    case Map.fetch(s.inflight, id) do
      {:ok, attempt} -> {:noreply, invoke(s, id, attempt)}
      :error -> {:noreply, s}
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

  defp claim(s, item) do
    identity = %{
      "workflow_id" => item.workflow_id,
      "attempt_id" => item.attempt_id,
      "claim_id" => "push-" <> item.attempt_id
    }

    placement = %{"labels" => s.endpoint.labels, "worker_instance" => s.instance_name}

    with {:ok, %{envelope: envelope, lease_until_unix_ms: lease}} <-
           worker(s, "claim", Map.merge(identity, placement)),
         {:ok, _} <- worker(s, "start", identity) do
      attempt = %{
        identity: identity,
        envelope:
          envelope |> Loom.Server.Router.json_value() |> Jason.encode!() |> Jason.decode!(),
        lease: lease,
        sequence: 0,
        tries: 0,
        ref: nil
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
    now = System.system_time(:millisecond)
    deadline = min(attempt.envelope["deadline_unix_ms"], now + s.endpoint.timeout_ms)
    token = Push.mint(s.endpoint, attempt.identity, deadline + 30_000)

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
    %{s | inflight: Map.put(s.inflight, id, %{attempt | ref: task.ref, tries: attempt.tries + 1})}
  end

  defp finished(s, ref, result) do
    case Enum.find(s.inflight, fn {_, a} -> a.ref == ref end) do
      nil ->
        s

      {id, attempt} ->
        case result do
          {:not_sent, reason} -> retry(s, id, attempt, reason)
          {:completion, completion} -> done(s, id, attempt, completion)
          {:lost, reason} -> done(s, id, attempt, lost(reason))
        end
    end
  end

  # Nothing reached the endpoint, so the same attempt is invoked again until its deadline.
  defp retry(s, id, attempt, reason) do
    delay = min(500 * Integer.pow(2, min(attempt.tries - 1, 6)), 30_000)

    if System.system_time(:millisecond) + delay < attempt.envelope["deadline_unix_ms"] - 1_000 do
      Logger.debug("push endpoint #{s.endpoint.name} unreachable: #{reason}")
      Process.send_after(self(), {:invoke, id}, delay)
      %{s | inflight: Map.put(s.inflight, id, %{attempt | ref: nil})}
    else
      done(s, id, attempt, %{
        "outcome" => "failed",
        "output" => %{"reason" => "endpoint_unreachable"},
        "receipt_ref" => "loom:push:unreachable",
        "retryable" => false
      })
    end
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
    request =
      {String.to_charlist(endpoint.url),
       Enum.map([{"user-agent", "loom-push/1"} | headers], fn {k, v} ->
         {String.to_charlist(k), String.to_charlist(v)}
       end), ~c"application/json", body}

    options = [
      timeout: timeout,
      connect_timeout: min(@connect_ms, timeout),
      autoredirect: false,
      ssl: [verify: :verify_peer, cacerts: :public_key.cacerts_get(), depth: 4]
    ]

    case :httpc.request(:post, request, options, body_format: :binary) do
      {:ok, {{_, 200, _}, _, response}} when byte_size(response) <= @max_response ->
        completion(response)

      {:ok, {{_, status, _}, _, _}} ->
        {:lost, "http_status_#{status}"}

      {:error, {:failed_connect, _}} ->
        {:not_sent, "failed_connect"}

      {:error, reason} ->
        {:lost, "transport: " <> inspect(reason, limit: 3)}
    end
  rescue
    error -> {:lost, "invoker: " <> Exception.message(error)}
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
