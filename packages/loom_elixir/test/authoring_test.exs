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
             A.validate(put_in(source(), ["steps", Access.at(0), "kind"], "loop")).diagnostics

    assert [%{code: "unsupported_version", path: "/schema_version"}] =
             A.validate(Map.put(source(), "schema_version", 2)).diagnostics
  end

  test "unknown fields are not atomized and limits/diagnostics are bounded" do
    A.decode(source())
    count = :erlang.system_info(:atom_count)

    for index <- 1..100 do
      assert {:error, [%{code: "unknown_field"}]} =
               A.decode(Map.put(source(), "unknown-#{index}", 1))
    end

    assert :erlang.system_info(:atom_count) == count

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
end
