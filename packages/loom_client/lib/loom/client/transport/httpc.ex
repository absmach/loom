# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Transport.Httpc do
  @moduledoc false
  @behaviour Loom.Client.Transport

  # A dedicated httpc profile that never queues a request on a busy connection,
  # by pipelining or keep-alive. The default profile can put a request behind a
  # slow one to the same host, so one long poll (a stream read with wait_ms, or a
  # synchronous request) would stall every other call. Separate connections keep
  # calls independent.
  @profile :loom_client

  @impl true
  def request(method, url, headers, body, timeout) do
    profile = ensure_profile()
    url = String.to_charlist(url)
    headers = Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
    request = if body == nil, do: {url, headers}, else: {url, headers, ~c"application/json", body}
    options = [timeout: timeout, connect_timeout: timeout, autoredirect: false, autoretry: 0]

    case :httpc.request(method, request, options, [body_format: :binary], profile) do
      {:ok, {{_, status, _}, _, bytes}} -> {:ok, status, bytes}
      {:error, reason} -> {:error, reason}
    end
  end

  defp ensure_profile do
    case :persistent_term.get({__MODULE__, :profile}, nil) do
      nil ->
        _ = Application.ensure_all_started(:inets)

        case :inets.start(:httpc, profile: @profile) do
          {:ok, _} -> :ok
          {:error, {:already_started, _}} -> :ok
        end

        :ok =
          :httpc.set_options(
            [max_pipeline_length: 0, max_keep_alive_length: 0, max_sessions: 64],
            @profile
          )

        :persistent_term.put({__MODULE__, :profile}, @profile)
        @profile

      profile ->
        profile
    end
  end
end
