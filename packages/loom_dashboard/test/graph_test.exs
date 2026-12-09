# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.GraphTest do
  use ExUnit.Case, async: true
  alias Loom.Dashboard.Graph

  test "fan-in and fan-out are laid out by dependencies rather than definition order" do
    steps = [
      %{id: "join", dependencies: ["left", "right"]},
      %{id: "right", dependencies: ["root"]},
      %{id: "root", dependencies: []},
      %{id: "left", dependencies: ["root"]}
    ]

    graph = Graph.layout(steps)
    nodes = Map.new(graph.nodes, &{&1.id, &1})
    assert nodes["root"].x < nodes["left"].x
    assert nodes["left"].x == nodes["right"].x
    assert nodes["left"].y != nodes["right"].y
    assert nodes["join"].x > nodes["left"].x
    assert length(graph.edges) == 4
  end

  test "vertical split graph separates parallel branches and keeps every node within its canvas" do
    steps = [
      %{id: "join", dependencies: ["left", "right"]},
      %{id: "left", dependencies: ["root"]},
      %{id: "right", dependencies: ["root"]},
      %{id: "root", dependencies: []}
    ]

    graph = Graph.layout(steps, :vertical)
    nodes = Map.new(graph.nodes, &{&1.id, &1})
    assert nodes["root"].y < nodes["left"].y
    assert nodes["left"].y == nodes["right"].y
    assert nodes["left"].x != nodes["right"].x
    assert nodes["join"].y > nodes["left"].y
    assert length(graph.edges) == 4

    for node <- graph.nodes do
      assert node.x + 220 <= graph.width
      assert node.y + 86 <= graph.height
    end
  end
end
