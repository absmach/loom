defmodule Loom.Client.Transport do
  @moduledoc false
  def request(client, method, path, body \\ nil) do
    url = String.to_charlist(String.trim_trailing(client.url, "/") <> path)
    headers = [{~c"authorization", String.to_charlist("Bearer " <> client.token)}]

    request =
      if method == :get,
        do: {url, headers},
        else: {url, headers, ~c"application/json", Jason.encode!(body)}

    timeout = Map.get(client, :timeout, 10_000)
    options = [timeout: timeout, connect_timeout: timeout, autoredirect: false, autoretry: 0]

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
