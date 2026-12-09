# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.RunsView do
  @moduledoc false

  @tabs [
    {"all", "All runs"},
    {"metrics", "Metrics"}
  ]
  def tabs, do: @tabs

  # An explicit selection wins over retained receipt bookmarks. Old receipt-only
  # URLs reveal their owning view; malformed values cannot choose another route.
  def resolve(params) do
    case Map.fetch(params, "view") do
      {:ok, view} when view in ~w(all metrics usage execution) ->
        view

      {:ok, _} ->
        "all"

      :error ->
        cond do
          present?(params["batch"]) -> "all"
          present?(params["budget"]) -> "usage"
          present?(params["capacity"]) or present?(params["outstanding"]) -> "execution"
          true -> "all"
        end
    end
  end

  def pending_control?(state, receipt) do
    present?(receipt) or not is_nil(state[:draft]) or not is_nil(state[:command]) or
      map_size(state[:selection] || %{}) > 0
  end

  defp present?(value), do: is_binary(value) and value != ""
end
