# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Output do
  @moduledoc false
  use Phoenix.Component
  alias Phoenix.LiveView.JS
  alias Loom.Dashboard.{Components, Inspection, EvaluationComparison}

  # Summarize only the host's bounded, validated report. These are reported check
  # observations, not a new acceptance verdict or a claim of complete coverage.
  def checks(%{error: false, report: %{panels: panels}}) do
    items = for %{kind: :checks, items: items} <- panels, item <- items, do: item
    counts = Enum.frequencies_by(items, & &1.status)

    %{
      state: if(items == [], do: :missing, else: :reported),
      passed: Map.get(counts, :passed, 0),
      failed: Map.get(counts, :failed, 0),
      unknown: Map.get(counts, :unknown, 0)
    }
  end

  def checks(%{error: true}), do: %{state: :unavailable}
  def checks(_), do: %{state: :missing}

  defp has_result?(inspection, artifacts) do
    Enum.any?(
      get_in(inspection || %{}, [:report, :panels]) || [],
      &(&1.kind in [:text, :diff] and &1.text != "")
    ) or
      Enum.any?(Map.get(artifacts || %{}, :entries, []), &(&1.status == :available))
  end

  attr(:evidence, :map, required: true)
  attr(:run, :map, required: true)
  attr(:inspection, :any, default: nil)
  attr(:artifacts, :any, default: nil)

  def panel(assigns) do
    assigns =
      assign(assigns,
        checks: checks(assigns.inspection),
        raw_open: not has_result?(assigns.inspection, assigns.artifacts)
      )

    ~H"""
    <div id="output-result">
      <div class="loom-output-layout">
        <Inspection.panel :if={@inspection} inspection={@inspection} result_first />
        <aside class="loom-output-evidence" aria-label="Execution and evidence package">
          <div id="output-verification" class="loom-output-summary">
            <div>
              <h3>Execution</h3>
              <Components.badge status={@evidence.status} />
              <p class="loom-muted">
                Status of this attempt. Completion does not establish output quality or approval.
              </p>
            </div>
            <div>
              <h3>Reported checks</h3>
              <p :if={@checks.state == :reported} class="loom-check-counts">
                <span class="loom-check-status is-passed">{@checks.passed} passed</span>
                <span class="loom-check-status is-failed">{@checks.failed} failed</span>
                <span class="loom-check-status is-unknown">{@checks.unknown} unknown</span>
              </p>
              <p :if={@checks.state == :missing}>No checks reported.</p>
              <p :if={@checks.state == :unavailable} role="status">Check evidence is unavailable.</p>
              <p class="loom-muted">
                Host-reported checks only. Review their subject, evaluator and coverage below.
              </p>
            </div>
          </div>
          <Components.artifact_links :if={@artifacts} artifacts={@artifacts} />
        </aside>
      </div>
      <EvaluationComparison.panel
        :if={@inspection && @inspection.report}
        report={@inspection.report}
        run={@run}
        comparison={Map.get(@inspection, :comparison)}
      />
      <details
        id={"recorded-output-#{@evidence.attempt_id}"}
        class="loom-recorded-output"
        open={@raw_open}
        phx-mounted={JS.ignore_attributes("open")}
      >
        <summary>Recorded output</summary>
        <Components.evidence_value evidence={@evidence} field={:output} />
      </details>
    </div>
    """
  end
end
