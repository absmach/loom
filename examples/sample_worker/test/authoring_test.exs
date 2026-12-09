# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule SampleWorker.AuthoringTest do
  use ExUnit.Case, async: true

  defmodule Control do
    use GenServer
    def start_link(value), do: GenServer.start_link(__MODULE__, value)
    def init(value), do: {:ok, value}
    def handle_call(:allowed, _, value), do: {:reply, value, value}
  end

  test "independent authoring worker recovers the exact durable receipt and leaves missing effects unknown" do
    refute Code.ensure_loaded?(:loom_control)
    refute Code.ensure_loaded?(:loom_store)

    directory =
      Path.join(System.tmp_dir!(), "authoring-worker-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    control = %{session: start_supervised!({Control, true})}

    envelope = %{
      "operation_id" => "original-effect",
      "operation" => "authoring.generate",
      "input" => %{"step" => %{"source" => "original"}}
    }

    options = %{directory: directory}
    assert :unknown == SampleWorker.Operation.recover(envelope, options)
    result = SampleWorker.Operation.execute(envelope, control, options)
    assert result["output"]["source"] == "original"
    assert result == SampleWorker.Operation.recover(envelope, options)
    changed = put_in(envelope, ["input", "step", "source"], "must-not-execute")
    assert result == SampleWorker.Operation.execute(changed, control, options)
    assert length(Path.wildcard(Path.join(directory, "*.json"))) == 1

    assert :unknown ==
             SampleWorker.Operation.recover(
               %{envelope | "operation_id" => "unknown-effect"},
               options
             )
  end

  test "revoked effect authority produces no receipt" do
    control = %{session: start_supervised!({Control, false})}

    assert_raise MatchError, fn ->
      SampleWorker.Operation.execute(%{}, control, %{directory: "/unused"})
    end
  end
end
