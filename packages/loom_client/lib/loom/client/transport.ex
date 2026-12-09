# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Transport do
  @moduledoc """
  JSON transport shared by every client API. Hosts may configure `:http_adapter`
  as a module implementing `request/5` below. Adapters must disable redirects and
  automatic retries: an unknown mutation outcome must retain its command ID.
  Credentials are resolved for each request and must not be logged by adapters.
  """
  @callback request(atom(), String.t(), [{String.t(), String.t()}], binary() | nil, pos_integer()) ::
              {:ok, non_neg_integer(), binary()} | {:error, term()}

  def request(client, method, path, body \\ nil) do
    url = String.trim_trailing(client.url, "/") <> path
    token = if is_function(client.token, 0), do: client.token.(), else: client.token
    headers = [{"authorization", "Bearer " <> token}]

    headers =
      case {Map.get(client, :tracing, false), :loom_trace.capture()} do
        {true, parent} when is_binary(parent) ->
          [{"traceparent", parent} | headers]

        _ ->
          headers
      end

    timeout = Map.get(client, :timeout, 10_000)
    adapter = Map.get(client, :http_adapter, Loom.Client.Transport.Httpc)
    bytes = if method == :get, do: nil, else: Jason.encode!(body)

    case adapter.request(method, url, headers, bytes, timeout) do
      {:ok, status, bytes} ->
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
