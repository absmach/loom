# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.Secrets do
  @moduledoc false
  import Bitwise

  # Read at application/pool startup, never in the release configuration provider.
  # Errors intentionally contain no path, contents, or connection configuration.
  def read_private(path) when is_binary(path) do
    with {:ok, %{type: :regular, mode: mode, size: size}} <- File.lstat(path),
         true <- band(mode, 0o077) == 0 and size in 1..4096,
         {:ok, value} <- File.read(path) do
      {:ok, value}
    else
      _ -> {:error, :invalid_secret_file}
    end
  end

  def read_private(_), do: {:error, :invalid_secret_file}

  def receipt_key do
    with {:ok, value} <- read_private(Application.get_env(:dashboard_host, :receipt_key_file)),
         {:ok, key} <- Base.decode16(String.trim(value), case: :mixed),
         true <- byte_size(key) == 32 do
      {:ok, key}
    else
      _ -> {:error, :receipt_authority_unavailable}
    end
  end

  def password do
    value =
      case Application.get_env(:dashboard_host, :postgres_password_file) do
        nil -> {:ok, System.get_env("LOOM_PG_PASSWORD", "")}
        file -> read_private(file)
      end

    case value do
      {:ok, bytes} ->
        password = String.trim_trailing(bytes, "\n")

        if byte_size(password) in 1..4096 and String.valid?(password) and
             not String.contains?(password, ["\n", "\r", <<0>>]) do
          {:ok, password}
        else
          {:error, :database_credentials_unavailable}
        end

      _ ->
        {:error, :database_credentials_unavailable}
    end
  end

  def password! do
    case password() do
      {:ok, value} -> value
      _ -> raise "Database credentials unavailable"
    end
  end
end
