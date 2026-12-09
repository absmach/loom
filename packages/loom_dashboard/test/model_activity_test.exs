# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.ModelActivityTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.ModelActivity

  defp entry(sequence, usage \\ nil) do
    %{
      sequence: sequence,
      redaction: :applied,
      metadata: %{
        "provider" => "<script>private</script>",
        "model" => "configured-model",
        "stage" => "review",
        "execution" => %{
          "schema_version" => 1,
          "category" => "model",
          "status" => "completed",
          "usage" => usage
        }
      }
    }
  end

  defp activity(entries),
    do: %{
      entries: entries,
      paused: false,
      gap: false,
      page: %{gap: false, cursor_ahead: false, capture_limit_reached: false}
    }

  test "reports preserve zero, unknown fields and individual scopes without inventing totals" do
    usage = %{"scope" => "turn", "input_tokens" => 123, "cached_input_tokens" => 0}

    html =
      render_component(&ModelActivity.panel/1,
        activity: activity([entry(4, usage), entry(9, usage)])
      )

    assert html =~ "#4 · turn"
    assert html =~ "#9 · turn"
    assert html =~ ">123</td>"
    assert html =~ ">0</td>"
    assert html =~ ">Unknown</td>"
    refute html =~ ">246</td>"
    refute html =~ "<script>"
    assert html =~ "Configured model"
    assert html =~ "reports are not summed"
  end

  test "invalid usage never becomes a valid charge or crashes rendering" do
    for usage <- [
          nil,
          [],
          "bad",
          %{"scope" => "future", "input_tokens" => 3},
          %{"scope" => "turn", "input_tokens" => -1},
          %{"scope" => "turn", "input_tokens" => 1.2},
          %{"scope" => "turn", "input_tokens" => 9_007_199_254_740_992},
          %{"scope" => "turn", "input_tokens" => 1, "private" => "SECRET"}
        ] do
      html = render_component(&ModelActivity.panel/1, activity: activity([entry(1, usage)]))
      assert html =~ "Unknown — no usable token report"
      refute html =~ "SECRET"
      refute html =~ "id=\"token-usage-reports\""
    end
  end

  test "invocation reports display cache writes without adding them to input" do
    usage = %{
      "scope" => "invocation",
      "input_tokens" => 44,
      "cached_input_tokens" => 20,
      "cache_creation_input_tokens" => 7,
      "output_tokens" => 7
    }

    html = render_component(&ModelActivity.panel/1, activity: activity([entry(1, usage)]))
    assert html =~ "#1 · invocation"
    assert html =~ "Cache write input"
    assert html =~ ">44</td>"
    assert html =~ ">7</td>"
    refute html =~ ">71</td>"
  end

  test "step reports explain partial coverage and remain individual records" do
    usage = %{
      "scope" => "step",
      "input_tokens" => 123,
      "cached_input_tokens" => 16,
      "cache_creation_input_tokens" => 7,
      "output_tokens" => 11,
      "reasoning_output_tokens" => 0
    }

    html =
      render_component(&ModelActivity.panel/1,
        activity: activity([entry(1, usage), entry(2, usage)])
      )

    assert html =~ "#1 · step"
    assert html =~ "#2 · step"
    assert html =~ "may omit other calls and subagents"
    assert html =~ ">123</td>"
    assert html =~ ">0</td>"
    refute html =~ ">246</td>"

    withheld = %{entry(1, usage) | redaction: :withheld}
    html = render_component(&ModelActivity.panel/1, activity: activity([withheld]))
    refute html =~ "#1 · step"
    refute html =~ "may omit other calls and subagents"
  end

  test "withheld, legacy and malformed metadata are not structured evidence" do
    base = entry(1)

    entries = [
      %{base | redaction: :withheld},
      %{base | metadata: %{"provider" => "codex", "event" => "turn.completed"}},
      %{base | metadata: ["invalid"]},
      put_in(base, [:metadata, "execution", "schema_version"], 2),
      put_in(base, [:metadata, "execution", "category"], "unknown"),
      put_in(base, [:metadata, "execution", "extra"], "SECRET")
    ]

    assert ModelActivity.rows(entries) == []
    html = render_component(&ModelActivity.panel/1, activity: activity(entries))
    assert html =~ "unavailable for this attempt"
    assert html =~ "Unknown — no usable token report"
    refute html =~ "SECRET"
  end

  test "reported models stay separate from configuration and aggregate tokens" do
    attribution = %{
      "schema_version" => 1,
      "scope" => "invocation",
      "models" => ["z-helper", "<b>main</b>"]
    }

    report =
      put_in(
        entry(1, %{"scope" => "invocation", "input_tokens" => 44}),
        [:metadata, "model_attribution"],
        attribution
      )

    html = render_component(&ModelActivity.panel/1, activity: activity([report, entry(2)]))
    assert html =~ "Configured model"
    assert html =~ "configured-model"
    assert html =~ "Reported models"
    assert html =~ "&lt;b&gt;main&lt;/b&gt;, z-helper · invocation"
    refute html =~ "<b>main</b>"
    assert html =~ ">Unknown</td>"
    assert html =~ ">44</td>"
    assert length(ModelActivity.rows([report])) == 1
    refute html =~ ">88</td>"

    withheld = %{report | redaction: :withheld}
    assert ModelActivity.rows([withheld]) == []
    refute render_component(&ModelActivity.panel/1, activity: activity([withheld])) =~ "z-helper"
  end

  test "invalid attribution stays unknown without discarding valid token reports" do
    base = %{"schema_version" => 1, "scope" => "invocation", "models" => ["model"]}

    invalid =
      [
        nil,
        [],
        "bad",
        Map.put(base, "schema_version", 2),
        Map.put(base, "scope", "future"),
        Map.put(base, "secret", "PRIVATE")
      ] ++
        Enum.map(
          [
            [],
            ["model", "model"],
            [nil],
            [<<255>>],
            [" "],
            [String.duplicate("m", 161)],
            Enum.map(1..9, &to_string/1),
            Enum.map(1..8, &(String.duplicate(<<1>>, 159) <> to_string(&1)))
          ],
          &Map.put(base, "models", &1)
        )

    for value <- invalid do
      report =
        put_in(
          entry(1, %{"scope" => "invocation", "input_tokens" => 44}),
          [:metadata, "model_attribution"],
          value
        )

      assert [%{attribution: nil, usage: %{"input_tokens" => 44}}] = ModelActivity.rows([report])
      html = render_component(&ModelActivity.panel/1, activity: activity([report]))
      assert html =~ ">Unknown</td>"
      assert html =~ ">44</td>"
      refute html =~ "PRIVATE"
    end
  end

  test "failed events remain visible and partial paused windows are explicit" do
    failed = put_in(entry(5), [:metadata, "execution", "status"], "failed")
    state = %{activity([failed]) | paused: true, gap: true}
    html = render_component(&ModelActivity.panel/1, activity: state)
    assert html =~ "Model · Failed"
    assert html =~ "paused"
    assert html =~ "window is incomplete"
  end
end
