# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.JsonCodeTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.Components

  test "colors JSON tokens while preserving exact copyable text and escaping host content" do
    value = %{
      "draft" => "<script>alert('host output')</script> & café",
      "escaped\"key" => "quoted \"value\" with \\ and a newline\n",
      "checks" => [true, false, :null, -12, 0, 1.25, 1.2e30],
      "nested" => %{"enabled" => true}
    }

    html = render_component(&Components.json_code/1, value: value)
    doc = LazyHTML.from_fragment(html)
    text = doc |> LazyHTML.query("pre code") |> LazyHTML.text()
    assert text == Components.json(value)
    assert Jason.decode!(text)["draft"] == value["draft"]
    refute html =~ "<script>"
    assert html =~ "&lt;script&gt;"

    for kind <- ~w(key string number boolean null punctuation) do
      assert Enum.count(LazyHTML.query(doc, ".loom-json-#{kind}")) > 0
    end

    assert doc |> LazyHTML.query(".loom-json-string") |> LazyHTML.text() =~ "<script>"
    assert doc |> LazyHTML.query(".loom-json-boolean") |> LazyHTML.text() =~ "false"
    assert doc |> LazyHTML.query(".loom-json-number") |> LazyHTML.text() =~ "-12"
  end

  test "supports root primitives and empty containers without adding whitespace" do
    for value <- [:null, true, false, 0, -0.5, "a: true 123", [], %{}] do
      html = render_component(&Components.json_code/1, value: value)

      assert html |> LazyHTML.from_fragment() |> LazyHTML.query("code") |> LazyHTML.text() ==
               Components.json(value)
    end
  end
end

defmodule Loom.Dashboard.CodecMarkingTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.{Access, Components}

  @sealed %{
    "loom:encrypted" => %{"v" => 1, "alg" => "A256GCM", "kid" => "k1", "iv" => "x", "data" => "y"}
  }

  test "JSON holding encrypted values is marked for the browser's codec, plaintext is not" do
    marked = fn value ->
      render_component(&Components.json_code/1, value: value)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("pre[data-loom-encrypted]")
      |> Enum.count()
    end

    assert marked.(@sealed) == 1
    assert marked.(%{"result" => [1, %{"answer" => @sealed}]}) == 1
    assert marked.(%{"result" => "loom:encrypted", "n" => 1}) == 0
    # A reference to an offloaded large payload is decoded by the same endpoint.
    assert marked.(%{"loom:offloaded" => %{"v" => 1, "sha256" => "ab", "size" => 9}}) == 1
    assert marked.([]) == 0
  end

  test "the codec option takes https (or loopback http) and a credentials mode" do
    assert Access.codec!(nil) == nil

    assert Access.codec!(endpoint: "https://codec.example.com/", credentials: :include) ==
             %{endpoint: "https://codec.example.com", credentials: "include"}

    assert %{credentials: "omit"} = Access.codec!(endpoint: "http://localhost:8787")
    assert_raise ArgumentError, fn -> Access.codec!(endpoint: "http://codec.example.com") end
    assert_raise MatchError, fn -> Access.codec!(endpoint: "https://c", credentials: :always) end
  end
end
