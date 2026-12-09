# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.RunListing do
  @moduledoc false

  def key(params), do: Map.take(params, ~w(workspace view q status from to after cursor))

  # Polling updates matching rows in place. Rows outside the latest bounded page
  # become content-free placeholders until explicit refresh; new rows never shove
  # a focused row down the table. No stale payload, link or action is retained.
  def reconcile(old, incoming) do
    latest = Map.new(incoming, &{&1.workflow_id, &1})
    before = MapSet.new(old, & &1.workflow_id)
    after_ids = MapSet.new(incoming, & &1.workflow_id)

    changed =
      MapSet.size(MapSet.difference(before, after_ids)) +
        MapSet.size(MapSet.difference(after_ids, before))

    rows =
      Enum.map(old, fn row ->
        Map.get(latest, row.workflow_id, %{workflow_id: row.workflow_id, outside_page: true})
      end)

    {rows, changed}
  end
end
