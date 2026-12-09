# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.TokenUsageTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.TokenUsage

  test "absolute reports distinguish explicit zero, missing counters and conflict" do
    report = %{status: :reported, counters: [%{name: "input_tokens", unit: "tokens", value: 0}]}
    html = render_component(&TokenUsage.attempt/1, report: report)
    assert html =~ "<dd>0</dd>"
    assert html =~ "<dd>Unknown</dd>"

    conflict =
      render_component(&TokenUsage.attempt/1,
        report: %{status: :conflict, counters: [], digest: "<script>"}
      )

    assert conflict =~ "Conflicting reports"
    refute conflict =~ "<script>"
    refute conflict =~ "<dd>0</dd>"
  end

  test "workflow report shows partial sums without inventing complete totals" do
    usage = %{
      status: :available,
      total_attempts: 8,
      metrics: [
        %{
          name: "input_tokens",
          unit: "tokens",
          reported_value: 123,
          total_value: :null,
          reported_count: 4,
          not_applicable_count: 1,
          unknown_count: 3,
          pending_count: 1,
          conflict_count: 1,
          complete: false
        }
      ]
    }

    html = render_component(&TokenUsage.workflow/1, usage: usage, workflow_id: "fixture")
    assert html =~ ">123</td>"
    assert html =~ ~r/<td>\s*Unknown\s*<\/td>/
    assert html =~ "3 unknown"
    assert html =~ "1 conflicting"
    assert html =~ "8 attempts"
    assert html =~ "including retries, repairs, failed and uncertain work"

    for status <- [:query_limit_exceeded, :amount_limit_exceeded, :workflow_changed] do
      html =
        render_component(&TokenUsage.workflow/1, usage: %{status: status}, workflow_id: "fixture")

      assert html =~ "Token totals are unavailable"
      refute html =~ ">123</td>"
    end
  end

  test "cache writes are a separate dimension and legacy reports remain unknown" do
    assert %{name: "cache_creation_input_tokens", unit: "tokens"} in TokenUsage.metrics()

    report = %{
      status: :reported,
      counters: [%{name: "cache_creation_input_tokens", unit: "tokens", value: 7}]
    }

    html = render_component(&TokenUsage.attempt/1, report: report)
    assert html =~ "Cache write input"
    assert html =~ "<dd>7</dd>"
    assert html =~ "<dd>Unknown</dd>"
  end
end
