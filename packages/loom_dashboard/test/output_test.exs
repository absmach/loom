# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.OutputTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.Output

  defp render_output(extra) do
    render_component(
      &Output.panel/1,
      Keyword.merge(
        [
          run: %{workflow_id: "workflow", steps: []},
          evidence: %{
            attempt_id: "attempt",
            status: :completed,
            output_available: true,
            output: %{"raw" => "<script>not HTML</script>"}
          }
        ],
        extra
      )
    )
  end

  defp inspection(panels),
    do: %{
      error: false,
      report: %{
        schema_version: 1,
        target: %{workflow_id: "workflow", step_id: "step", attempt_id: "attempt"},
        panels: panels
      }
    }

  test "completed execution retains failed and unknown check observations and opens the result first" do
    checks = %{
      id: "checks",
      title: "Checks",
      kind: :checks,
      items: [
        %{label: "Quality", status: :failed, detail: "Too short"},
        %{label: "Coverage", status: :unknown, detail: "Not recorded"}
      ]
    }

    text = %{
      id: "result",
      title: "Result",
      kind: :text,
      text: "<script>excerpt</script>",
      truncated: true
    }

    html = render_output(inspection: inspection([checks, text, %{text | id: "second"}]))
    assert html =~ "Completed"
    assert html =~ "1 failed"
    assert html =~ "1 unknown"
    assert html =~ "Completion does not establish output quality or approval"
    assert html =~ "Partial excerpt"
    assert html =~ "&lt;script&gt;excerpt"
    refute html =~ "<script>"
    assert html =~ ~r/<details[^>]*id="inspection-attempt-result"[^>]*\sopen(?:\s|>)/
    refute html =~ ~r/<details[^>]*id="inspection-attempt-second"[^>]*\sopen(?:\s|>)/
    refute html =~ ~r/<details[^>]*id="recorded-output-attempt"[^>]*\sopen(?:\s|>)/
    {result, _} = :binary.match(html, "id=\"inspection-attempt-result\"")
    {checks, _} = :binary.match(html, "id=\"inspection-attempt-checks\"")
    {raw, _} = :binary.match(html, "id=\"recorded-output-attempt\"")
    assert result < checks and checks < raw
  end

  test "absent and unavailable reports never become zero checks and keep recorded output accessible" do
    for report <- [nil, inspection([]), %{error: true, report: nil}] do
      html = render_output(inspection: report)
      assert html =~ ~r/(No checks reported|Check evidence is unavailable)/
      refute html =~ "0 passed"
      assert html =~ ~r/<details[^>]*id="recorded-output-attempt"[^>]*\sopen(?:\s|>)/
      assert html =~ "&lt;script&gt;not HTML"
    end
  end

  test "available artifacts lead recorded output while expired artifacts retain the fallback" do
    artifact = %{
      id: "file",
      label: "Result file",
      status: :available,
      path: "/artifact",
      byte_size: nil,
      sha256: nil
    }

    html = render_output(artifacts: %{error: false, entries: [artifact]})
    {file, _} = :binary.match(html, "Result file")
    {raw, _} = :binary.match(html, "Recorded output")
    assert file < raw
    refute html =~ ~r/<details[^>]*id="recorded-output-attempt"[^>]*\sopen(?:\s|>)/
    html = render_output(artifacts: %{error: false, entries: [%{artifact | status: :expired}]})
    assert html =~ "Expired"
    refute html =~ "href=\"/artifact\""
    assert html =~ ~r/<details[^>]*id="recorded-output-attempt"[^>]*\sopen(?:\s|>)/
  end
end
