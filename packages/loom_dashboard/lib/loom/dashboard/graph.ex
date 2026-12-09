# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Graph do
  @moduledoc false
  def layout(steps, direction \\ :horizontal) do
    by_id = Map.new(steps, &{&1.id, &1})
    ranks = Enum.reduce(steps, %{}, fn step, memo -> elem(rank(step.id, by_id, memo), 1) end)

    {nodes, rows} =
      Enum.map_reduce(steps, %{}, fn step, rows ->
        column = ranks[step.id]
        row = Map.get(rows, column, 0)

        {Map.merge(
           step,
           if(direction == :vertical,
             do: %{x: row * 260 + 40, y: column * 112 + 20},
             else: %{x: column * 290 + 40, y: row * 130 + 50}
           )
         ), Map.put(rows, column, row + 1)}
      end)

    positions = Map.new(nodes, &{&1.id, &1})

    edges =
      for node <- nodes, dependency <- node.dependencies do
        from = positions[dependency]

        %{
          id: dependency <> ":" <> node.id,
          path:
            if(direction == :vertical,
              do:
                "M #{from.x + 110} #{from.y + 86} C #{from.x + 110} #{from.y + 102}, #{node.x + 110} #{node.y - 16}, #{node.x + 110} #{node.y}",
              else:
                "M #{from.x + 220} #{from.y + 43} C #{from.x + 255} #{from.y + 43}, #{node.x - 35} #{node.y + 43}, #{node.x} #{node.y + 43}"
            )
        }
      end

    %{
      nodes: nodes,
      edges: edges,
      width:
        if(direction == :vertical,
          do: max(300, Enum.max(Map.values(rows), fn -> 1 end) * 260 + 40),
          else: max(880, (Enum.max(Map.values(ranks), fn -> 0 end) + 1) * 290 + 30)
        ),
      height:
        if(direction == :vertical,
          do: max(230, (Enum.max(Map.values(ranks), fn -> 0 end) + 1) * 112 + 20),
          else: max(230, Enum.max(Map.values(rows), fn -> 1 end) * 130 + 90)
        )
    }
  end

  defp rank(id, steps, memo) do
    case Map.fetch(memo, id) do
      {:ok, value} ->
        {value, memo}

      :error ->
        {levels, memo} =
          Enum.map_reduce(steps[id].dependencies, memo, fn dep, acc -> rank(dep, steps, acc) end)

        value = Enum.max(levels, fn -> -1 end) + 1
        {value, Map.put(memo, id, value)}
    end
  end
end
