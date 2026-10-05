defmodule Loom.Client.Transport.Httpc do
  @moduledoc false
  @behaviour Loom.Client.Transport

  @impl true
  def request(method, url, headers, body, timeout) do
    url = String.to_charlist(url)
    headers = Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
    request = if body == nil, do: {url, headers}, else: {url, headers, ~c"application/json", body}
    options = [timeout: timeout, connect_timeout: timeout, autoredirect: false, autoretry: 0]

    case :httpc.request(method, request, options, body_format: :binary) do
      {:ok, {{_, status, _}, _, bytes}} -> {:ok, status, bytes}
      {:error, reason} -> {:error, reason}
    end
  end
end
