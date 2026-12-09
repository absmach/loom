# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Pools do
  @moduledoc false
  @fields ~w(pool command_id expected_revision limit application_limit account_limit rate_limit window_ms accounts)a
  def decode(body) when is_map(body) do
    fields = Map.new(@fields, &{Atom.to_string(&1), &1})

    if Enum.all?(Map.keys(body), &Map.has_key?(fields, &1)) do
      native = Map.new(body, fn {k, v} -> {fields[k], v} end)

      case native do
        %{accounts: accounts} when is_list(accounts) and length(accounts) in 1..64 ->
          converted =
            Enum.map(accounts, fn
              %{"application" => a, "tenant" => t, "weight" => w} = row when map_size(row) == 3 ->
                %{application: a, tenant: t, weight: w}

              _ ->
                :invalid
            end)

          {:ok, %{native | accounts: converted}}

        _ ->
          {:ok, native}
      end
    else
      {:error, %{code: :invalid_request}}
    end
  end

  def decode(_), do: {:error, %{code: :invalid_request}}
end
