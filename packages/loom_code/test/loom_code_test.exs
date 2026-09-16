defmodule Loom.CodeTest do
  use ExUnit.Case

  test "Elixir facade uses the coding application without installing a coding engine profile" do
    assert {:ok, []} = Loom.Code.projects()
    assert {:error, :project_not_found} = Loom.Code.status("missing")

    assert {:error, :invalid_instance_options} =
             Loom.Instance.start_link(id: "coding-is-an-app", storage: :ets, profile: :coding)
  end
end
