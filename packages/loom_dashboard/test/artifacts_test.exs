# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.ArtifactsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.{Artifacts, Components}

  defmodule Host do
    def artifact_links(%{result: result, owner: owner}, target) do
      send(owner, {:target, target})

      case result do
        :raise -> raise "private host details"
        :throw -> throw(:private_host_details)
        :exit -> exit(:private_host_details)
        value -> value
      end
    end
  end

  defp list(result) do
    Artifacts.list(Host, %{result: result, owner: self()}, %{
      workflow_id: "workflow",
      step_id: "step",
      attempt_id: "attempt"
    })
  end

  test "opt-in catalog gets the bound identity and only exposes declared link fields" do
    assert is_nil(Artifacts.list(__MODULE__, %{}, %{}))
    assert list({:ok, []}) == %{entries: [], error: false}

    entry = %{
      label: "Report <script>bad</script>",
      path: "/artifacts/report?version=1",
      secret: "private"
    }

    page = list({:ok, [entry]})
    assert_receive {:target, %{workflow_id: "workflow", step_id: "step", attempt_id: "attempt"}}
    assert [normalized] = page.entries
    assert Map.take(normalized, [:label, :path]) == Map.take(entry, [:label, :path])
    assert normalized.status == :available
    assert normalized.byte_size == nil and normalized.sha256 == nil
    html = render_component(&Components.artifact_links/1, artifacts: page)
    assert html =~ "href=\"/artifacts/report?version=1\""
    assert html =~ "&lt;script&gt;"
    refute html =~ "private"
    refute html =~ "<script>"
    refute html =~ "File details"
  end

  test "availability states have no links and metadata remains optional and bounded" do
    for status <- [:omitted, :expired, :unavailable] do
      page = list({:ok, [%{label: "Saved report", status: status}]})
      refute page.error
      html = render_component(&Components.artifact_links/1, artifacts: page)
      assert html =~ "Saved report"
      refute html =~ "href="
      refute html =~ "File details"
      assert list({:ok, [%{label: "Saved report", status: status, path: "/stale"}]}).error
      assert list({:ok, [%{label: "Saved report", status: status, byte_size: 1}]}).error
    end

    entry = %{
      label: "Empty report",
      path: "/report",
      byte_size: 0,
      sha256: String.duplicate("a", 64)
    }

    page = list({:ok, [entry]})
    html = render_component(&Components.artifact_links/1, artifacts: page)
    assert html =~ "File details"
    assert html =~ "0 bytes"
    assert html =~ entry.sha256
    assert hd(page.entries).id == hd(list({:ok, [Map.put(entry, :byte_size, 10)]}).entries).id
    assert length(Enum.uniq_by(list({:ok, [entry, entry]}).entries, & &1.id)) == 2

    for bad <- [
          Map.put(entry, :status, :future),
          Map.put(entry, :status, "available"),
          Map.put(entry, :byte_size, -1),
          Map.put(entry, :byte_size, 1.1),
          Map.put(entry, :byte_size, 9_007_199_254_740_992),
          Map.put(entry, :sha256, "bad"),
          Map.put(entry, :sha256, String.duplicate("A", 64)),
          Map.put(entry, :sha256, <<255>>)
        ] do
      assert list({:ok, [bad]}).error
    end
  end

  test "unsafe destinations, malformed entries and oversized catalogs fail closed" do
    paths = [
      "https://example.com/report",
      "//example.com",
      "javascript:alert(1)",
      "data:text/html,hi",
      "relative/report",
      "/\\example.com",
      "/%5cexample.com",
      "/%2fexample.com",
      "/\n/evil",
      "/%0a/evil",
      "/report#fragment",
      "",
      <<255>>,
      "/" <> String.duplicate("a", 2048)
    ]

    for path <- paths do
      assert list({:ok, [%{label: "Report", path: path}]}) == %{entries: [], error: true}
    end

    for entry <- [
          %{},
          %{label: "", path: "/ok"},
          %{label: <<255>>, path: "/ok"},
          %{label: String.duplicate("a", 161), path: "/ok"},
          %{label: "x", path: nil}
        ] do
      assert list({:ok, [entry]}).error
    end

    entry = %{label: "Report", path: "/report"}
    refute list({:ok, List.duplicate(entry, 20)}).error
    assert list({:ok, List.duplicate(entry, 21)}).error
  end

  test "host errors reveal no details and empty catalogs differ from unavailable ones" do
    for result <- [:raise, :throw, :exit, {:error, "secret"}, {:ok, :invalid}] do
      page = list(result)
      assert page == %{entries: [], error: true}
      html = render_component(&Components.artifact_links/1, artifacts: page)
      assert html =~ "currently unavailable"
      refute html =~ "secret"
    end

    html = render_component(&Components.artifact_links/1, artifacts: list({:ok, []}))
    assert html =~ "No artifacts available for this attempt"
    refute html =~ "currently unavailable"
  end
end
