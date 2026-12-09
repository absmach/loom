# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Credentials do
  @moduledoc """
  Rotatable file-backed credential resolver for a trusted deployment host.

  Every request reads a bounded JSON file containing SHA-256 token fingerprints and
  explicitly scoped principals. Replace the complete file atomically to overlap or
  revoke credentials. Invalid/unavailable files fail closed; no last-known authority
  cache is used. Native application policy is still mandatory.
  """
  @roles ~w(application operator accounting reporter worker)

  def resolver(file) when is_binary(file), do: fn token -> authenticate(file, token) end

  def inspect_file(file) do
    with {:ok, bytes, entries} <- read(file) do
      {:ok,
       %{
         entries: length(entries),
         digest: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
       }}
    end
  end

  def authenticate(file, token) when is_binary(token) and byte_size(token) in 24..4096 do
    with {:ok, _, entries} <- read(file) do
      fingerprint = Base.encode16(:crypto.hash(:sha256, token), case: :lower)

      Enum.reduce(entries, :error, fn {hash, principal}, result ->
        if Plug.Crypto.secure_compare(hash, fingerprint), do: {:ok, principal}, else: result
      end)
    else
      _ -> :error
    end
  end

  def authenticate(_, _), do: :error

  defp read(file) do
    with {:ok, %{size: size}} when size in 1..65_536 <- File.stat(file),
         {:ok, bytes} when byte_size(bytes) <= 65_536 <- read_bounded(file),
         {:ok, %{"version" => 1, "credentials" => rows} = doc} <- Jason.decode(bytes),
         true <- map_size(doc) == 2 and is_list(rows) and length(rows) in 1..64,
         entries <- Enum.map(rows, &entry/1),
         true <- Enum.all?(entries, &match?({:ok, _, _}, &1)),
         hashes <- Enum.map(entries, &elem(&1, 1)),
         true <- length(Enum.uniq(hashes)) == length(hashes) do
      {:ok, bytes, Enum.map(entries, fn {:ok, hash, principal} -> {hash, principal} end)}
    else
      _ -> {:error, :invalid_credentials}
    end
  rescue
    _ -> {:error, :invalid_credentials}
  end

  defp read_bounded(file) do
    case :file.open(String.to_charlist(file), [:read, :binary, :raw]) do
      {:ok, io} ->
        try do
          :file.read(io, 65_537)
        after
          :file.close(io)
        end

      error ->
        error
    end
  end

  defp entry(
         %{
           "token_sha256" => hash,
           "scope" => scope,
           "actor" => actor,
           "roles" => roles,
           "workflows" => workflows
         } = row
       ) do
    extra = Map.get(row, "scopes")

    with true <-
           map_size(row) == if(is_nil(extra), do: 5, else: 6) and is_binary(hash) and
             Regex.match?(~r/\A[a-f0-9]{64}\z/, hash),
         {:ok, scopes} <- extra_scopes(extra),
         true <-
           fields?(scope, ~w(application tenant resource)) and
             fields?(actor, ~w(id authority_ref)),
         true <-
           is_list(roles) and roles != [] and length(roles) <= 5 and
             Enum.all?(roles, &(&1 in @roles)),
         true <-
           is_list(workflows) and length(workflows) <= 64 and Enum.all?(workflows, &workflow?/1),
         principal <-
           %{
             context: %{
               schema_version: 1,
               scope: %{
                 application: scope["application"],
                 tenant: scope["tenant"],
                 resource: scope["resource"]
               },
               actor: %{id: actor["id"], authority_ref: actor["authority_ref"]}
             },
             roles: Enum.map(roles, &role/1),
             workflows: Enum.map(workflows, &List.to_tuple/1)
           }
           |> then(fn p -> if scopes, do: Map.put(p, :scopes, scopes), else: p end),
         true <- Loom.Server.Access.valid?(principal) do
      {:ok, hash, principal}
    else
      _ -> :error
    end
  end

  defp entry(_), do: :error

  # Optional "scopes" (worker credentials only; Access.valid?/1 enforces that and the bounds).
  defp extra_scopes(nil), do: {:ok, nil}

  defp extra_scopes(list) when is_list(list) do
    if Enum.all?(list, &fields?(&1, ~w(application tenant resource))),
      do:
        {:ok,
         Enum.map(
           list,
           &%{application: &1["application"], tenant: &1["tenant"], resource: &1["resource"]}
         )},
      else: :error
  end

  defp extra_scopes(_), do: :error

  defp fields?(map, fields) when is_map(map),
    do: Enum.sort(Map.keys(map)) == Enum.sort(fields) and Enum.all?(Map.values(map), &id?/1)

  defp fields?(_, _), do: false
  defp workflow?([name, version]), do: id?(name) and id?(version)
  defp workflow?(_), do: false
  defp id?(value), do: is_binary(value) and byte_size(value) in 1..256 and String.valid?(value)

  for role <- @roles do
    defp role(unquote(role)), do: unquote(String.to_atom(role))
  end
end
