# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.ReadToken do
  @moduledoc """
  Run read tokens: short-lived bearer tokens that let a browser read the runs they
  name, and nothing else, so a frontend can follow a run live without holding an
  application credential.

  Configure a secret on the server (`read_tokens: [secret: {:env, "LOOM_READ_TOKEN_SECRET"}]`,
  at least 32 bytes; a list rotates), then mint a token with an application
  credential: `POST /v1/runs/:id/read-tokens` (optional `ttl_seconds`, 60 to 86,400,
  default 3,600), `client.createReadToken(runId)` in JavaScript, or `mint/4` in the
  backend. A token carries the minting context and up to 16 run IDs, and allows only
  `GET /v1/runs/:id` and `GET /v1/runs/:id/stream` for them until it expires. Every
  read still asks the host's policy for `read` with that context, so revoking the
  minting actor's access also stops its tokens.
  """

  @prefix "loom-read."
  @max_runs 16
  @default_ttl_ms 3_600_000
  @max_ttl_ms 86_400_000

  @doc false
  # Idempotent: the plug's init may run again on an initialized config.
  def config!(nil), do: nil
  def config!(%{secrets: _} = config), do: config

  def config!(options) do
    case Keyword.get(options, :secret) do
      nil -> nil
      secret -> %{secrets: secrets!(secret)}
    end
  end

  defp secrets!(list) when is_list(list) and list != [], do: Enum.flat_map(list, &secrets!/1)
  defp secrets!({:env, name}), do: secrets!(System.fetch_env!(name))
  defp secrets!(raw) when is_binary(raw) and byte_size(raw) >= 32, do: [raw]
  defp secrets!(_), do: raise(ArgumentError, "read token secrets must be at least 32 bytes")

  @doc """
  A token for `run_ids` (one or a list, at most 16) under `context`, valid for
  `ttl_ms`. `secret` is the server's `read_tokens` secret (or its config). Returns
  `{:ok, token, expires_at_unix_ms}`.
  """
  def mint(secret, context, run_ids, ttl_ms \\ @default_ttl_ms)

  def mint(%{secrets: [secret | _]}, context, run_ids, ttl_ms),
    do: mint(secret, context, run_ids, ttl_ms)

  def mint(secret, %{scope: scope, actor: actor}, run_ids, ttl_ms) when is_binary(secret) do
    runs = List.wrap(run_ids)

    if runs != [] and length(runs) <= @max_runs and Enum.all?(runs, &is_binary/1) and
         is_integer(ttl_ms) and ttl_ms in 60_000..@max_ttl_ms do
      expires = System.os_time(:millisecond) + ttl_ms

      payload =
        %{
          "v" => 1,
          "s" => %{"a" => scope.application, "t" => scope.tenant, "r" => scope.resource},
          "u" => actor.id,
          "g" => actor.authority_ref,
          "w" => runs,
          "e" => expires
        }
        |> Jason.encode!()
        |> Base.url_encode64(padding: false)

      {:ok, @prefix <> payload <> "." <> mac(secret, payload), expires}
    else
      {:error, :invalid_request}
    end
  end

  defp mac(secret, payload) do
    key = :crypto.mac(:hmac, :sha256, secret, "loom-read-token-v1")
    :crypto.mac(:hmac, :sha256, key, payload) |> Base.url_encode64(padding: false)
  end

  @doc false
  def token?(token), do: String.starts_with?(token, @prefix)

  @doc false
  # The principal a valid, unexpired token stands for: the minting context,
  # limited to reading its runs.
  def authenticate(%{secrets: secrets}, @prefix <> token) do
    with [payload, signature] <- String.split(token, ".", parts: 2),
         true <- Enum.any?(secrets, &:crypto.hash_equals(mac(&1, payload), signature)),
         {:ok, json} <- Base.url_decode64(payload, padding: false),
         {:ok,
          %{
            "v" => 1,
            "s" => %{"a" => a, "t" => t, "r" => r},
            "u" => u,
            "g" => g,
            "w" => runs,
            "e" => e
          }} <-
           Jason.decode(json),
         true <- e > System.os_time(:millisecond) do
      {:ok,
       %{
         context: %{
           schema_version: 1,
           scope: %{application: a, tenant: t, resource: r},
           actor: %{id: u, authority_ref: g}
         },
         workflows: [],
         roles: [:application],
         read_runs: runs
       }}
    else
      _ -> :error
    end
  end

  def authenticate(_, _), do: :error

  @doc false
  def ttl(%{"ttl_seconds" => s}) when is_integer(s) and s >= 60 and s <= 86_400,
    do: {:ok, s * 1000}

  def ttl(%{"ttl_seconds" => _}), do: :error
  def ttl(_), do: {:ok, @default_ttl_ms}
end
