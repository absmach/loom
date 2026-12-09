# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.AuthoringTest do
  use ExUnit.Case, async: true
  alias Loom.Authoring, as: A

  def source do
    {:ok, bytes} = A.encode(Loom.Testing.fixture())
    :json.decode(bytes)
  end

  test "native roundtrip, deterministic serialization, shared structural schema and null" do
    definition = source() |> put_in(["steps", Access.at(0), "input"], %{"nullable" => :null})
    assert {:ok, native} = A.decode(definition)
    assert {:ok, bytes} = A.encode(native)
    assert {:ok, ^native} = A.decode(bytes)
    assert {:ok, ^bytes} = A.encode(native)
    assert {:ok, _} = Loom.Workflow.validate(native)
    assert A.schema()["properties"]["steps"]["maxItems"] == 256
    assert A.schema()["properties"]["limits"]["properties"]["max_steps"]["maximum"] == 1024

    assert {:ok, from_nil} =
             A.decode(put_in(definition, ["steps", Access.at(0), "input", "nullable"], nil))

    assert from_nil == native
  end

  test "JSON text is decoded once and opaque values are bounded before schema traversal" do
    {:ok, bytes} = A.encode(Loom.Testing.fixture())
    encoded_string = :json.encode(bytes) |> IO.iodata_to_binary()
    assert {:error, [%{code: "invalid_type", path: ""}]} = A.decode(encoded_string)
    huge_nodes = Map.put(source(), "many", Enum.to_list(1..16_384))
    assert [%{code: "payload_limit_exceeded"}] = A.validate(huge_nodes).diagnostics
  end

  test "source pointers distinguish missing dependency, cycles, duplicate IDs, unsupported and version" do
    bad = put_in(source(), ["steps", Access.at(1), "dependencies"], ["missing"])

    assert [%{code: "unknown_dependency", path: "/steps/1/dependencies/0"}] =
             A.validate(bad).diagnostics

    cycle = put_in(source(), ["steps", Access.at(0), "dependencies"], ["review"])
    assert Enum.all?(A.validate(cycle).diagnostics, &(&1.code == "dependency_cycle"))
    refute A.validate(cycle).valid
    duplicate = put_in(source(), ["steps", Access.at(1), "id"], "draft")
    assert Enum.any?(A.validate(duplicate).diagnostics, &(&1.code == "duplicate_step"))

    assert [%{code: "unsupported_feature", path: "/steps/0/kind"}] =
             A.validate(put_in(source(), ["steps", Access.at(0), "kind"], "unknown")).diagnostics

    assert [%{code: "unsupported_version", path: "/schema_version"}] =
             A.validate(Map.put(source(), "schema_version", 2)).diagnostics
  end

  test "unknown fields are not atomized and limits/diagnostics are bounded" do
    prefix = "unknown-#{System.unique_integer([:positive, :monotonic])}"

    for index <- 1..100 do
      key = "#{prefix}-#{index}"
      assert_raise ArgumentError, fn -> String.to_existing_atom(key) end

      assert {:error, [%{code: "unknown_field"}]} =
               A.decode(Map.put(source(), key, 1))

      assert_raise ArgumentError, fn -> String.to_existing_atom(key) end
    end

    assert [%{code: "payload_limit_exceeded"}] =
             A.validate(String.duplicate("x", 131_073)).diagnostics

    deep = Enum.reduce(1..30, 0, fn _, value -> %{"x" => value} end)
    assert [%{code: "payload_limit_exceeded"}] = A.validate(deep).diagnostics

    bad =
      put_in(
        source(),
        ["steps", Access.at(0), "dependencies"],
        Enum.map(1..100, &"missing-#{&1}")
      )

    assert length(A.validate(bad).diagnostics) == 32
    assert A.validate(bad).truncated
  end

  test "operation version, unavailable and nested input contract diagnostics" do
    catalogue = [
      %{"operation" => "fixture.draft", "version" => "2"},
      %{"operation" => "fixture.review", "version" => "1"}
    ]

    assert [%{code: "incompatible_operation_version", path: "/steps/0/operation_version"}] =
             A.validate(source(), catalogue).diagnostics

    assert Enum.all?(A.validate(source(), []).diagnostics, &(&1.code == "operation_unavailable"))

    schema = %{
      "type" => "object",
      "properties" => %{"mode" => %{"type" => "integer"}},
      "required" => ["mode"],
      "additionalProperties" => false
    }

    catalogue = [
      %{"operation" => "fixture.draft", "version" => "1", "input_schema" => schema},
      %{"operation" => "fixture.review", "version" => "1"}
    ]

    assert [%{code: "input_mismatch", path: "/steps/0/input/mode"}] =
             A.validate(source(), catalogue).diagnostics

    refute A.Schema.valid_contract?(%{"type" => "string", "$ref" => "unknown"})
  end

  test "loop phases and child definitions share native contracts and precise nested diagnostics" do
    base = Loom.Testing.fixture()

    loop =
      %{base | steps: [], limits: %{base.limits | max_steps: 20}}
      |> Loom.Workflow.loop(
        "repair",
        %{operation: "fixture.draft", operation_version: "1", input: %{}},
        %{operation: "fixture.review", operation_version: "1", input: %{}},
        max_iterations: 3
      )
      |> Loom.Workflow.wait("wait", "reviewed", 1000, ["repair"])

    parent = %{base | steps: []} |> Loom.Workflow.child("child", loop, %{})
    {:ok, bytes} = A.encode(parent)
    assert {:ok, ^parent} = A.decode(bytes)
    raw = :json.decode(bytes)
    assert A.validate(raw).valid

    assert Enum.any?(
             A.validate(raw, []).diagnostics,
             &(&1.path == "/steps/0/definition/steps/0/verify/operation")
           )

    bad =
      put_in(raw, ["steps", Access.at(0), "definition", "steps", Access.at(1), "dependencies"], [
        "missing"
      ])

    refute A.validate(bad).valid

    assert [%{path: "/steps/0/definition/steps/1/dependencies/0", code: "unknown_dependency"}] =
             A.validate(bad).diagnostics

    invalid =
      put_in(
        raw,
        ["steps", Access.at(0), "definition", "steps", Access.at(0), "max_iterations"],
        0
      )

    assert [%{path: "/steps/0/definition/steps/0/max_iterations"}] =
             A.validate(invalid).diagnostics

    assert [%{kind: :child}, %{kind: :loop}, %{kind: :wait}] = A.summary(parent).controls
  end
end
