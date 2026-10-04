defmodule Loom.Client do
  @moduledoc """
  Engine-independent v1 HTTP client. Returns string-keyed JSON maps.

  Configure `%{url: "https://loom.example", token: token, timeout: 10_000}`.
  Commands require caller-owned stable IDs and reviewed revisions. This client
  never retries automatically: after a transport error the outcome is unknown;
  replay the identical command to recover its receipt. Events use bounded pages.
  """

  def submit(client, command), do: request(client, :post, "/v1/runs", command)
  def get(client, id), do: request(client, :get, path(id))
  def list(client, options \\ []), do: query(client, "/v1/runs", options)

  def attempts(client, id, options \\ []),
    do: query(client, path(id) <> "/attempts", options)

  def attempt(client, id, step, attempt),
    do: request(client, :get, attempt_path(id, step, attempt))

  def activity(client, id, step, attempt, options \\ []),
    do: query(client, attempt_path(id, step, attempt) <> "/activity", options)

  def spans(client, id, step, attempt, options \\ []),
    do: query(client, attempt_path(id, step, attempt) <> "/spans", options)

  def child_runs(client, id, step, attempt, options \\ []),
    do: query(client, attempt_path(id, step, attempt) <> "/child-runs", options)

  def cancel(client, id, command), do: request(client, :post, path(id) <> "/cancel", command)

  def decide_gate(client, id, command),
    do: request(client, :post, path(id) <> "/gate-decisions", command)

  def events(client, id, options \\ []), do: query(client, path(id) <> "/events", options)

  defp query(client, path, options),
    do: request(client, :get, path <> "?" <> URI.encode_query(options))

  defp attempt_path(id, step, attempt),
    do: path(id) <> "/steps/" <> segment(step) <> "/attempts/" <> segment(attempt)

  defp path(id), do: "/v1/runs/" <> segment(id)
  defp segment(id), do: URI.encode(id, &URI.char_unreserved?/1)

  defp request(client, method, path, body \\ nil) do
    url = String.to_charlist(String.trim_trailing(client.url, "/") <> path)
    headers = [{~c"authorization", String.to_charlist("Bearer " <> client.token)}]

    request =
      if method == :get,
        do: {url, headers},
        else: {url, headers, ~c"application/json", Jason.encode!(body)}

    timeout = Map.get(client, :timeout, 10_000)
    options = [timeout: timeout, connect_timeout: timeout, autoredirect: false]

    case :httpc.request(method, request, options, body_format: :binary) do
      {:ok, {{_, status, _}, _, bytes}} ->
        case Jason.decode(bytes) do
          {:ok, value} when status in 200..299 -> {:ok, value}
          {:ok, value} -> {:error, %{status: status, response: value}}
          _ -> {:error, %{status: status, reason: :invalid_response}}
        end

      {:error, reason} ->
        {:error, %{reason: :transport_error, detail: reason}}
    end
  end
end
