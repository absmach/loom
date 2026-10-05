defmodule Loom.Airlock.Gateway do
  @moduledoc """
  Durable Airlock gateway host backed by Loom's stable-call ledger and a bounded
  persistent outbox. Configure a host module delegating `prepare_call/1` and
  `capture_call/1` to this process under Airlock's `:durable_host` option.

  Options: `:name`, `:journal`, and `:policy`. The trusted policy implements:
  `admission(attribution)` -> `{:ok, %{client: worker_client, identity: claim,
  max_tokens: n, max_microunits: n}}`; it must validate provider request limits
  against that worst case. `settlement(report)` returns `{:ok, %{tokens: n,
  microunits: n, receipt_ref: ref}}` only for complete verified provider evidence,
  or `:unknown`. Product prices and entitlements stay in the host policy.
  `client(identity)` resolves a current worker credential for outbox redelivery.

  Neither credentials nor prompts are persisted. Unknown calls retain reservations.
  `drain/1` retries usage capture only, never the original model request.
  """
  use GenServer
  alias Loom.Client.Worker, as: W
  alias Loom.Client.Worker.Journal
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])
  def prepare_call(server, call), do: GenServer.call(server, {:prepare, call}, 5000)
  def capture_call(server, report), do: GenServer.call(server, {:capture, report}, 5000)

  def attempt_status(server, id) do
    GenServer.call(server, {:attempt_status, id}, 5000)
  catch
    :exit, _ -> :unknown
  end

  def drain(server), do: GenServer.call(server, :drain, 30_000)
  @impl true
  def init(opts), do: {:ok, Map.new(opts)}
  @impl true
  def format_status(status), do: Map.put(status, :state, :redacted)
  @impl true
  def handle_call({:attempt_status, id}, _, s) do
    result =
      try do
        with {:ok, %{client: client, identity: identity}} <- s.policy.binding(id),
             true <- identity["attempt_id"] == id,
             {:ok, %{"allowed" => true}} <- W.runtime_status(client, identity) do
          {:running, identity["claim_id"]}
        else
          _ -> :unknown
        end
      rescue
        _ -> :unknown
      catch
        _, _ -> :unknown
      end

    {:reply, result, s}
  end

  def handle_call({:prepare, call}, _, s) do
    result =
      with {:ok, grant} <- s.policy.admission(call),
           true <- is_binary(call.call_id),
           command <-
             Map.merge(Map.take(grant.identity, ~w(workflow_id attempt_id claim_id)), %{
               "call_id" => call.call_id,
               "max_tokens" => grant.max_tokens,
               "max_microunits" => grant.max_microunits
             }),
           entry <- %{
             "identity" => %{"attempt_id" => call.call_id},
             "reservation" => command,
             "phase" => "reserving"
           },
           nil <- find(s, call.call_id),
           :ok <- Journal.put(s.journal, entry),
           {:ok, _} <- reserve(s, grant.client, command),
           :ok <- Journal.put(s.journal, Map.put(entry, "phase", "reserved")) do
        :ok
      else
        _ -> {:error, %{status: 503, message: "model usage admission unavailable"}}
      end

    {:reply, result, s}
  end

  def handle_call({:capture, report}, _, s) do
    result =
      with entry when is_map(entry) <- find(s, report.call_id),
           true <- entry["reservation"]["attempt_id"] == report.attempt_id,
           {:ok, fields} <- s.policy.settlement(report),
           command <-
             Map.merge(
               Map.take(entry["reservation"], ~w(workflow_id attempt_id claim_id call_id)),
               string_keys(fields)
             ),
           true <- not Map.has_key?(entry, "capture") or entry["capture"] == command,
           :ok <-
             Journal.put(
               s.journal,
               Map.merge(entry, %{"phase" => "capture", "capture" => command})
             ) do
        # The durable outbox is the acknowledgement even when Loom is unavailable.
        deliver(s, Map.put(entry, "capture", command))
        :ok
      else
        # reservation remains, with no fabricated zero settlement
        :unknown -> :ok
        _ -> {:error, :capture_unavailable}
      end

    {:reply, result, s}
  end

  def handle_call(:drain, _, s) do
    pending = Journal.page(s.journal, 16) |> Enum.filter(&Map.has_key?(&1, "capture"))
    delivered = Enum.count(pending, &(deliver(s, &1) == :ok))
    {:reply, %{examined: length(pending), delivered: delivered}, s}
  end

  defp reserve(s, client, command) do
    case W.reserve_usage(client, command) do
      {:error, %{status: status}} = error when status in [400, 403, 404, 409, 413, 415, 422] ->
        # A definitive rejection never reached the provider. Ambiguous replies
        # retain the reservation intent and cannot silently replenish capacity.
        :ok = Journal.delete(s.journal, command["call_id"])
        error

      result ->
        result
    end
  end

  defp deliver(s, entry) do
    with {:ok, client} <- s.policy.client(entry["reservation"]),
         {:ok, %{"status" => "settled"}} <- W.capture_usage(client, entry["capture"]) do
      Journal.delete(s.journal, entry["identity"]["attempt_id"])
    else
      _ -> :pending
    end
  end

  defp find(s, id),
    do: Enum.find(Journal.records(s.journal), &(&1["identity"]["attempt_id"] == id))

  defp string_keys(fields), do: Map.new(fields, fn {k, v} -> {to_string(k), v} end)
end
