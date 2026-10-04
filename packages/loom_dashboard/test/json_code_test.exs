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
