# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomSdkDefinitionsTest do
  # The definition the Python, JavaScript and Go builders produce (each SDK's
  # tests compare against this file) is one Loom accepts and runs as written.
  use ExUnit.Case, async: true

  @golden Path.expand("../../../scripts/fixtures/definitions/every_kind.json", __DIR__)

  test "the definition every SDK builder produces is valid workflow-v1" do
    source = File.read!(@golden)

    assert %{valid: true, diagnostics: [], definition_digest: digest} =
             Loom.Authoring.validate(source)

    assert is_binary(digest)
    {:ok, definition} = Loom.Authoring.decode(source)

    assert Enum.map(definition.steps, & &1.kind) ==
             [:operation, :gate, :wait, :sleep, :child, :map, :loop, :operation]
  end
end
