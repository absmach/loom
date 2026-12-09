# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.NavigationTest do
  use ExUnit.Case, async: true
  alias Loom.Dashboard.Access

  defmodule Legacy do
    def resolve(_), do: {:ok, %{instance: :fixture, context: %{}, title: "Legacy"}}
  end

  defmodule Host do
    def navigation(session), do: session.catalog

    def resolve_target(session, id) do
      send(self(), {:resolved, id})

      case session[:result] do
        :raise -> raise "private host error"
        :exit -> exit(:unavailable)
        nil -> Legacy.resolve(session)
        result -> result
      end
    end
  end

  defmodule Partial do
    def navigation(_), do: {:ok, %{}}
  end

  defp catalog,
    do: %{
      default: "one",
      targets: [%{id: "one", label: "Workspace one"}, %{id: "0", label: "Zero"}]
    }

  test "legacy resolvers remain supported and never accept an explicit selector" do
    assert {nil, {:ok, %{title: "Legacy"}}} = Access.load(Legacy, %{}, nil)

    for id <- ["", "one", %{}, ["one"]] do
      assert {nil, {:error, %{code: :forbidden}}} = Access.load(Legacy, %{}, id)
    end

    assert {nil, {:error, _}} = Access.load(Partial, %{}, nil)
  end

  test "only exact catalog IDs reach resolution; labels are not selectors" do
    session = %{catalog: {:ok, catalog()}}
    assert {%{selected: "one"}, {:ok, _}} = Access.load(Host, session, nil)
    assert_receive {:resolved, "one"}
    assert {%{selected: "0"}, {:ok, _}} = Access.load(Host, session, "0")
    assert_receive {:resolved, "0"}

    for id <- ["", "Workspace one", "absent", %{}, String.duplicate("a", 65)] do
      assert {_, {:error, %{code: :forbidden}}} = Access.load(Host, session, id)
      refute_receive {:resolved, _}, 0
    end

    assert Loom.Dashboard.Live.path("/loom", %{"workspace" => "0"}) == "/loom?workspace=0"
  end

  test "malformed, duplicate, oversized and failed catalogs deny without resolution" do
    valid = catalog()

    for response <- [
          {:error, :private},
          :bad,
          {:ok, %{valid | default: "missing"}},
          {:ok, %{valid | targets: []}},
          {:ok, %{valid | targets: List.duplicate(hd(valid.targets), 2)}},
          {:ok, %{valid | targets: for(n <- 1..51, do: %{id: "w#{n}", label: "Workspace"})}},
          {:ok, %{default: "bad/id", targets: [%{id: "bad/id", label: "Bad"}]}},
          {:ok, %{valid | targets: [%{id: "one", label: <<255>>}]}},
          {:ok, %{valid | targets: [%{id: "one", label: String.duplicate("x", 161)}]}}
        ] do
      assert {nil, {:error, %{code: :forbidden}}} = Access.load(Host, %{catalog: response}, nil)
      refute_receive {:resolved, _}, 0
    end
  end

  test "resolution failure preserves safe choices but never exposes callback errors" do
    for result <- [:raise, :exit, {:error, :private}, {:ok, %{title: "bad"}}] do
      assert {%{targets: [_, _]}, {:error, %{code: :forbidden}}} =
               Access.load(Host, %{catalog: {:ok, catalog()}, result: result}, nil)
    end
  end
end
