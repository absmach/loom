# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.ChildRuns do
  @moduledoc false
  use Phoenix.Component
  alias Loom.Dashboard.{Components, Live, RunNavigation}

  def parent_path(base, parent, params \\ %{}) do
    Live.run_path(
      base,
      parent.workflow_id,
      Map.merge(context(params), %{
        "tab" => "execution",
        "execution_view" => "timeline",
        "step" => parent.step_id,
        "attempt" => parent.attempt_id,
        "span" => parent[:span_id],
        "pane" => "inspector"
      })
    )
  end

  def child_path(base, child, params) do
    Live.run_path(base, child.workflow_id, Map.put(context(params), "execution_view", "timeline"))
  end

  defp context(params),
    do: Map.merge(RunNavigation.context(params), Map.take(params, ["workspace"]))

  attr(:params, :map, default: %{})
  attr(:parent, :any, default: nil)
  attr(:base, :string, required: true)

  def parent(assigns) do
    ~H"""
    <p :if={is_map(@parent)} id="parent-run-link" class="loom-muted">
      <.link :if={@parent.availability == :available} navigate={parent_path(@base, @parent, @params)}>
        ← Parent run: {@parent.name} · {@parent.step_id}
      </.link>
      <span :if={@parent.availability != :available}>Parent run evidence unavailable.</span>
    </p>
    """
  end

  defp call_label(spans, id) do
    case Enum.find(spans, &(&1.span_id == id)) do
      nil -> "Linked to a recorded call"
      span -> "From " <> span.name
    end
  end

  attr(:params, :map, default: %{})
  attr(:spans, :list, default: [])
  attr(:page, :map, required: true)
  attr(:base, :string, required: true)

  def rows(assigns) do
    ~H"""
    <div
      :for={child <- @page.child_runs}
      class="loom-timing-row loom-timing-child-run"
      data-child-run={if child.availability == :available, do: child.workflow_id}
    >
      <.link
        :if={child.availability == :available}
        class="loom-timing-label"
        style="padding-left: 52px"
        navigate={child_path(@base, child, @params)}
      >
        <strong>{child.name} ↗</strong>
        <span>Child run · {Components.label(child.status)}</span>
        <small>{if child.parent_span_id == :null,
          do: "From this attempt",
          else: call_label(@spans, child.parent_span_id)}</small>
      </.link>
      <div :if={child.availability != :available} class="loom-timing-label" style="padding-left: 52px">
        <strong>Child run unavailable</strong>
        <span>Access or retained evidence is unavailable.</span>
      </div>
      <.link
        :if={child.availability == :available}
        class="loom-timing-track"
        tabindex="-1"
        navigate={child_path(@base, child, @params)}
        aria-label={"Open child run " <> child.name}
      >
        <span class="loom-timing-note">Open child run →</span>
      </.link>
      <div :if={child.availability != :available} class="loom-timing-track">
        <span class="loom-timing-note">Child timeline unavailable</span>
      </div>
    </div>
    """
  end
end
