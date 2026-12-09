# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.RunControlsTest do
  # Pause, unpause and rewind on the run page, the run's origin, and acting on
  # every run a list search selects.
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias Loom.Dashboard.{Actions, Components, SearchBulk}

  defmodule Host do
    def actions(_, _),
      do: [:cancel, :pause, :unpause, :rewind, :resolve_step, :reschedule_timer, :answer]

    def authorize_action(_, _, _), do: :ok
  end

  defmodule Scorer do
    def actions(_, _), do: [:cancel, :rewind, :score_run]
    def authorize_action(_, _, _), do: :ok
  end

  defmodule CancelOnly do
    def actions(_, _), do: [:cancel]
    def authorize_action(_, _, _), do: :ok
  end

  test "pause is offered for running runs, unpause for paused ones, rewind for finished ones" do
    Code.ensure_loaded!(Host)
    Code.ensure_loaded!(CancelOnly)
    step = %{id: "draft", status: :completed}

    assert Actions.available(Host, %{}, %{status: :running}, step) == [:cancel, :pause]
    assert Actions.available(Host, %{}, %{status: :paused}, step) == [:unpause, :cancel]
    assert Actions.available(Host, %{}, %{status: :failed}, step) == [:rewind]
    assert Actions.available(Host, %{}, %{status: :failed}, nil) == []
    # Only what the host offers.
    assert Actions.available(CancelOnly, %{}, %{status: :running}, step) == [:cancel]
    assert Actions.available(CancelOnly, %{}, %{status: :paused}, step) == [:cancel]
  end

  test "a run is scored while it runs or after it finished, and lists its scores" do
    Code.ensure_loaded!(Scorer)
    step = %{id: "draft", status: :completed}
    assert :score_run in Actions.available(Scorer, %{}, %{status: :running}, step)
    assert Actions.available(Scorer, %{}, %{status: :completed}, step) == [:rewind, :score_run]

    access = %{instance: :i, context: %{}}
    {:ok, pending} = Actions.begin(:score_run, %{workflow_id: "w1", name: "f"}, step, access)
    assert "dashboard-" <> _ = pending.command.score_id

    assert {:ok, %{name: "quality", value: 0.8, comment: "good"}} =
             Actions.prepare(Scorer, access, pending, %{
               "name" => " quality ",
               "value" => "0.8",
               "comment" => "good"
             })

    assert {:ok, %{value: 3} = command} =
             Actions.prepare(Scorer, access, pending, %{
               "name" => "stars",
               "value" => "3",
               "comment" => ""
             })

    refute Map.has_key?(command, :comment)

    assert {:error, %{code: :invalid_score}} =
             Actions.prepare(Scorer, access, pending, %{"name" => "q", "value" => "high"})

    assert {:error, %{code: :invalid_score}} =
             Actions.prepare(Scorer, access, pending, %{"name" => "", "value" => "1"})

    html =
      render_component(&Components.operator_actions/1,
        run: %{workflow_id: "w1", revision: 1},
        selected: step,
        actions: [],
        pending: pending
      )

    assert html =~ "Score run" and html =~ ~s(name="action[value]")

    origin =
      render_component(&Components.run_origin/1,
        run: %{
          workflow_id: "w1",
          scores: [
            %{
              score_id: "e1",
              name: "quality",
              value: 0.4,
              comment: "missed it",
              source: %{actor_id: "ana"}
            },
            %{score_id: "s1", name: "quality", value: 0.9, source: %{step_id: "agent"}}
          ]
        },
        base: "/loom",
        params: %{}
      )

    assert origin =~ "Scores" and origin =~ "missed it" and origin =~ "by ana" and
             origin =~ "step agent"
  end

  test "a sleeping or waiting step's timer can be moved, to now by default" do
    Code.ensure_loaded!(Host)
    sleeping = %{id: "nap", status: :sleeping}
    assert :reschedule_timer in Actions.available(Host, %{}, %{status: :running}, sleeping)
    assert :reschedule_timer in Actions.available(Host, %{}, %{status: :paused}, sleeping)

    refute :reschedule_timer in Actions.available(Host, %{}, %{status: :running}, %{
             id: "x",
             status: :waiting_children
           })

    access = %{instance: :i, context: %{}}

    {:ok, pending} =
      Actions.begin(:reschedule_timer, %{workflow_id: "w1", name: "f"}, sleeping, access)

    assert {:ok, %{delay_ms: 0, reason: "skip it", step_id: "nap"}} =
             Actions.prepare(Host, access, pending, %{
               "delay_seconds" => "",
               "reason" => "skip it"
             })

    assert {:ok, %{delay_ms: 90_000}} =
             Actions.prepare(Host, access, pending, %{
               "delay_seconds" => "90",
               "reason" => "later"
             })

    assert {:error, %{code: :invalid_delay}} =
             Actions.prepare(Host, access, pending, %{"delay_seconds" => "-1", "reason" => "x"})

    assert {:error, %{code: :reason_required}} =
             Actions.prepare(Host, access, pending, %{"delay_seconds" => "0", "reason" => " "})

    html =
      render_component(&Components.operator_actions/1,
        run: %{workflow_id: "w1", revision: 1},
        selected: sleeping,
        actions: [],
        pending: pending
      )

    assert html =~ "Move timer" and html =~ ~s(name="action[delay_seconds]")
  end

  test "a waiting step can be completed with an output or skipped" do
    Code.ensure_loaded!(Host)
    waiting = %{id: "hold", status: :waiting_signal}
    assert :resolve_step in Actions.available(Host, %{}, %{status: :running}, waiting)
    assert :resolve_step in Actions.available(Host, %{}, %{status: :paused}, waiting)

    refute :resolve_step in Actions.available(Host, %{}, %{status: :running}, %{
             id: "x",
             status: :running
           })

    access = %{instance: :i, context: %{}}

    {:ok, pending} =
      Actions.begin(:resolve_step, %{workflow_id: "w1", name: "flow"}, waiting, access)

    assert {:ok, %{outcome: :completed, output: %{"ok" => 1}, reason: "lost signal"}} =
             Actions.prepare(Host, access, pending, %{
               "outcome" => "completed",
               "output" => ~s({"ok": 1}),
               "reason" => "lost signal"
             })

    assert {:ok, skipped} =
             Actions.prepare(Host, access, pending, %{
               "outcome" => "skipped",
               "reason" => "not needed"
             })

    assert skipped.outcome == :skipped and not Map.has_key?(skipped, :output)

    assert {:error, %{code: :invalid_step_output}} =
             Actions.prepare(Host, access, pending, %{
               "outcome" => "completed",
               "output" => "{x",
               "reason" => "r"
             })

    assert {:error, %{code: :reason_required}} =
             Actions.prepare(Host, access, pending, %{"outcome" => "skipped", "reason" => ""})

    html =
      render_component(&Components.operator_actions/1,
        run: %{workflow_id: "w1", revision: 1},
        selected: waiting,
        actions: [],
        pending: Map.put(pending, :run_name, "flow")
      )

    assert html =~ ~s(name="action[outcome]") and html =~ ~s(name="action[output]")
  end

  test "a step waiting on its question is answered with JSON" do
    Code.ensure_loaded!(Host)

    q = %{
      step_id: "agent",
      key: "refund",
      question: %{"amount" => 120},
      answer_schema: %{"type" => "object"},
      deadline_unix_ms: 0,
      asked_at_unix_ms: 0
    }

    run = %{workflow_id: "w1", name: "flow", revision: 3, status: :running, questions: [q]}
    waiting = %{id: "agent", status: :waiting_signal}
    assert :answer in Actions.available(Host, %{}, run, waiting)
    refute :answer in Actions.available(Host, %{}, run, %{id: "other", status: :waiting_signal})
    refute :answer in Actions.available(CancelOnly, %{}, run, waiting)

    access = %{instance: :i, context: %{}}
    {:ok, pending} = Actions.begin(:answer, run, waiting, access)
    assert pending.command.key == "refund" and pending.question == q

    assert {:ok, %{answer: %{"approved" => true}, key: "refund", step_id: "agent"}} =
             Actions.prepare(Host, access, pending, ~s({"approved": true}))

    assert {:ok, %{answer: :null}} = Actions.prepare(Host, access, pending, "null")
    assert {:error, %{code: :invalid_answer}} = Actions.prepare(Host, access, pending, "{x")
    assert {:error, %{code: :invalid_answer}} = Actions.prepare(Host, access, pending, " ")

    assert {:error, %{code: :question_not_waiting}} =
             Actions.begin(:answer, %{run | questions: []}, waiting, access)

    html =
      render_component(&Components.operator_actions/1,
        run: run,
        selected: waiting,
        actions: [],
        pending: pending
      )

    assert html =~ ~s(name="action[answer]") and html =~ "amount" and
             html =~ "The answer must match"

    origin = render_component(&Components.run_origin/1, run: run, base: "/loom", params: %{})
    assert origin =~ "Waiting for an answer" and origin =~ "step=agent"
  end

  test "a rewind takes an optional corrected input; pause needs a reason" do
    Code.ensure_loaded!(Host)
    run = %{workflow_id: "w1", name: "flow", revision: 3}
    access = %{instance: :i, context: %{}}
    {:ok, rewind} = Actions.begin(:rewind, run, %{id: "draft"}, access)
    refute Map.has_key?(rewind.command, :expected_revision)

    assert {:ok, %{step_id: "draft"} = plain} = Actions.prepare(Host, access, rewind, "")
    refute Map.has_key?(plain, :step_inputs)

    assert {:ok, %{step_inputs: [%{step_id: "draft", input: %{"q" => 1}}]}} =
             Actions.prepare(Host, access, rewind, ~s({"q": 1}))

    assert {:error, %{code: :invalid_step_input}} = Actions.prepare(Host, access, rewind, "{nope")

    {:ok, pause} = Actions.begin(:pause, run, %{id: "draft"}, access)
    assert {:error, %{code: :reason_required}} = Actions.prepare(Host, access, pause, " ")

    assert {:ok, %{reason: "looping", workflow_id: "w1"}} =
             Actions.prepare(Host, access, pause, "looping")
  end

  test "the confirmation asks for what each action needs" do
    run = %{workflow_id: "w1", name: "flow", revision: 3, status: :failed}

    for {action, field, absent} <- [
          {:rewind, "action[input]", "Reviewed revision"},
          {:pause, "action[reason]", "Reviewed revision"}
        ] do
      {:ok, pending} = Actions.begin(action, run, %{id: "draft"}, %{instance: :i, context: %{}})

      html =
        render_component(&Components.operator_actions/1,
          run: run,
          selected: %{id: "draft"},
          actions: [],
          pending: pending
        )

      assert html =~ ~s(name="#{field}")
      refute html =~ absent
      refute html =~ "This run changed"
    end
  end

  test "the run says when it was paused, started detached or rewound with corrections" do
    html =
      render_component(&Components.run_origin/1,
        run: %{
          pause: %{actor_id: "ana", reason: "looping", paused_at_unix_ms: 0},
          started_by: %{workflow_id: "wf-parent", step_id: "agent", key: "bg"},
          rewound_from: %{workflow_id: "wf-old", step_id: "search", corrected_inputs: ["search"]}
        },
        base: "/loom",
        params: %{}
      )

    assert html =~ "Paused" and html =~ "looping" and html =~ "ana"
    assert html =~ "Started detached by" and html =~ "wf-parent"
    assert html =~ "with corrected input for search" and html =~ "Rewound from"

    forked =
      render_component(&Components.run_origin/1,
        run: %{
          pause: :null,
          started_by: :null,
          rewound_from: %{workflow_id: "wf-live", step_id: "draft", forked_at_unix_ms: 1}
        },
        base: "/loom",
        params: %{}
      )

    assert forked =~ "Forked from" and forked =~ "wf-live"
    refute forked =~ "Rewound from"

    quiet =
      render_component(&Components.run_origin/1,
        run: %{pause: :null, started_by: :null, rewound_from: :null},
        base: "/loom",
        params: %{}
      )

    refute quiet =~ "run-origin"
  end

  test "the list's filters become the bulk selection, and the preview says what a batch takes" do
    assert {:ok, %{created_from_unix_ms: from, created_before_unix_ms: before} = only_range} =
             SearchBulk.selection(%{"from" => "2026-11-01T00:00", "to" => "2026-11-02T00:00"})

    assert before - from == 86_400_000 and map_size(only_range) == 2

    assert {:ok, %{search: "agent", status: :paused}} =
             SearchBulk.selection(%{
               "from" => "2026-11-01T00:00",
               "to" => "2026-11-02T00:00",
               "q" => "agent",
               "status" => "paused"
             })

    assert :error = SearchBulk.selection(%{"from" => "bad", "to" => "2026-11-02T00:00"})

    state = %{
      SearchBulk.empty()
      | operations: [:cancel, :pause],
        operation: :pause,
        preview: %{
          matched: 7,
          eligible: 5,
          selected: 5,
          limit: 100,
          sample: [%{name: "agent", workflow_id: "wf-1", status: :running}],
          selection: %{}
        }
    }

    html = render_component(&SearchBulk.panel/1, state: state)
    assert html =~ "7 runs match" and html =~ "5 can be" and html =~ "paused"
    assert html =~ "wf-1" and html =~ "Pause 5 runs"

    buttons = render_component(&SearchBulk.panel/1, state: %{state | preview: nil})
    assert buttons =~ "Cancel all matching" and buttons =~ "Pause all matching"
    assert render_component(&SearchBulk.panel/1, state: SearchBulk.empty()) == ""
  end
end
