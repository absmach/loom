defmodule Loom.Code.EvaluationEnvironmentTest do
  use ExUnit.Case, async: true

  test "unavailable tool observation leaves it unknown while retaining runtime evidence" do
    missing =
      Path.join(System.tmp_dir!(), "missing-environment-#{System.unique_integer([:positive])}")

    entries =
      Loom.Code.EvaluationEnvironment.capture(missing, %{timeout_ms: 100, max_output_bytes: 1024})

    assert Enum.any?(entries, &(&1["name"] == "Elixir" and &1["version"] == System.version()))
    assert Enum.any?(entries, &(&1["name"] == "Loom Code"))
    refute Enum.any?(entries, &(&1["name"] == "Git"))
    assert Enum.all?(entries, &(&1["source"] == "observed"))
  end
end
