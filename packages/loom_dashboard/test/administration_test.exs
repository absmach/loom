# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.AdministrationTest do
  use ExUnit.Case, async: true
  alias Loom.Dashboard.Administration

  defmodule Legacy do
  end

  defmodule Host do
    def administration(value, _), do: {:ok, value}
  end

  defmodule Broken do
    def administration(_, _), do: raise("unavailable")
  end

  test "optional catalogs fail closed on invalid entries, paths and editable authority" do
    valid = %{
      entries: [%{id: "one", label: "Workspace", details: [%{label: "Name", value: "Team"}]}]
    }

    assert %{data: ^valid, error: nil} = Administration.read(Host, valid, :settings)
    assert %{data: nil, error: :unconfigured} = Administration.read(Legacy, %{}, :settings)
    assert %{data: nil, error: :unavailable} = Administration.read(Broken, %{}, :settings)

    for invalid <- [
          Map.put(valid, :editable, true),
          Map.put(valid, :editable, "true"),
          %{valid | entries: valid.entries ++ valid.entries},
          put_in(valid, [:entries, Access.at(0), :path], "//outside.example"),
          put_in(valid, [:entries, Access.at(0), :path], "/\\outside.example"),
          Map.put(valid, :templates, [%{id: "one", label: "Unbound template"}])
        ] do
      assert %{data: nil, error: :unavailable} = Administration.read(Host, invalid, :settings)
    end
  end
end
