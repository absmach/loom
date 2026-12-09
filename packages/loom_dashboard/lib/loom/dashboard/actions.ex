# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Actions do
  @moduledoc false

  def available(resolver, access, run, selected, evidence \\ nil) do
    legal =
      if selected && selected.status == :waiting_gate,
        do: [:approve, :reject, :cancel],
        else: [:cancel]

    offered = permissions(resolver, access, run)
    retry = get_in(run, [:continuation, :retry])

    retry_actions =
      if is_map(retry) and retry.eligible and is_map(evidence) and
           is_map(selected) and retry.attempt_id == evidence.attempt_id and
           retry.step_id == selected.id,
         do: Enum.filter([:retry, :schedule_retry], &(&1 in offered)),
         else: []

    schedule = get_in(run, [:continuation, :retry_schedule])

    cancel_schedule =
      if :cancel_retry in offered and is_map(schedule) and schedule.status == :scheduled,
        do: [:cancel_retry],
        else: []

    usage = if usage_pending?(evidence) and :reconcile in offered, do: [:reconcile], else: []

    # A step waiting with no attempt running can be completed or skipped by hand.
    resolvable =
      if is_map(selected) and selected.status in [:waiting_signal, :sleeping, :waiting_children],
        do: [:resolve_step],
        else: []

    # A sleeping or waiting step's timer can be moved (to now by default).
    resolvable =
      if is_map(selected) and selected.status in [:waiting_signal, :sleeping],
        do: [:reschedule_timer | resolvable],
        else: resolvable

    # A step waiting on a question it asked (ctx.ask) can be answered.
    resolvable = if question(run, selected), do: [:answer | resolvable], else: resolvable

    cond do
      run.status in [:running, :waiting_for_approval] ->
        Enum.filter(legal ++ [:pause] ++ resolvable ++ [:score_run], &(&1 in offered)) ++ usage

      run.status == :paused ->
        Enum.filter([:unpause, :cancel] ++ resolvable ++ [:score_run], &(&1 in offered))

      # An ended run's uncertain attempt still holds its outstanding slot: its
      # outcome can still be checked (or its effect stopped), which settles it.
      run.status in [:completed, :failed, :cancelled, :rejected] and is_map(selected) ->
        Enum.filter([:rewind, :score_run], &(&1 in offered)) ++
          Enum.uniq(
            usage ++
              Enum.filter(
                [:reconcile, :cancel_effect],
                &(&1 in offered and recoverable?(evidence, &1))
              )
          )

      run.status == :suspended ->
        Enum.filter([:reconcile, :cancel_effect], &(&1 in offered and recoverable?(evidence, &1))) ++
          retry_actions ++
          cancel_schedule ++
          if(:cancel in offered and get_in(run, [:admission_hold, :cancellable]) == true,
            do: [:cancel],
            else: []
          ) ++
          if(:resume in offered and get_in(run, [:continuation, :eligible]) == true,
            do: [:resume],
            else: []
          )

      true ->
        usage
    end
  end

  def permissions(resolver, access, run) do
    if function_exported?(resolver, :actions, 2) and
         function_exported?(resolver, :authorize_action, 3) do
      offered = resolver.actions(access, run)

      if is_list(offered),
        do:
          Enum.filter(
            [
              :approve,
              :reject,
              :cancel,
              :pause,
              :unpause,
              :rewind,
              :resolve_step,
              :reschedule_timer,
              :score_run,
              :answer,
              :reconcile,
              :cancel_effect,
              :resume,
              :retry,
              :schedule_retry,
              :cancel_retry
            ],
            &(&1 in offered)
          ),
        else: []
    else
      []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  def identity(access), do: {access.instance, access.context}

  def begin(action, run, selected, access, evidence \\ nil) do
    id = "dashboard-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

    command =
      case action do
        :schedule_retry ->
          {:ok,
           Loom.Workflow.schedule_retry(
             run,
             selected.id,
             evidence.attempt_id,
             id,
             System.os_time(:millisecond) + 60_000
           )}

        :cancel_retry ->
          {:ok, Loom.Workflow.cancel_retry(run, id)}

        :retry ->
          {:ok, Loom.Workflow.retry(run, selected.id, evidence.attempt_id, id)}

        :resume ->
          {:ok, Loom.Workflow.resumption(run, id)}

        :cancel_effect ->
          {:ok, Loom.Workflow.effect_cancellation(run, selected.id, evidence.attempt_id, id)}

        :reconcile ->
          {:ok, Loom.Workflow.reconciliation(run, selected.id, evidence.attempt_id, id)}

        :cancel ->
          {:ok, Loom.Workflow.cancellation(run, id, "Operator cancellation")}

        # No revision: an operator stopping an agent should not race its progress.
        pausing when pausing in [:pause, :unpause] ->
          {:ok, %{schema_version: 1, command_id: id, workflow_id: run.workflow_id, reason: ""}}

        :rewind ->
          {:ok,
           %{
             schema_version: 1,
             command_id: id,
             workflow_id: run.workflow_id,
             step_id: selected.id
           }}

        :resolve_step ->
          {:ok,
           %{
             schema_version: 1,
             command_id: id,
             workflow_id: run.workflow_id,
             step_id: selected.id,
             outcome: :completed,
             reason: ""
           }}

        :score_run ->
          {:ok,
           %{schema_version: 1, workflow_id: run.workflow_id, score_id: id, name: "", value: 0}}

        :reschedule_timer ->
          {:ok,
           %{
             schema_version: 1,
             command_id: id,
             workflow_id: run.workflow_id,
             step_id: selected.id,
             delay_ms: 0,
             reason: ""
           }}

        :answer ->
          case question(run, selected) do
            %{key: key} ->
              {:ok,
               %{
                 schema_version: 1,
                 command_id: id,
                 workflow_id: run.workflow_id,
                 step_id: selected.id,
                 key: key,
                 answer: :null
               }}

            _ ->
              {:error, %{code: :question_not_waiting}}
          end

        decision when decision in [:approve, :reject] ->
          with {:ok, command} <-
                 Loom.Workflow.decision(run, selected.id, id, decision, "pending-host-receipt") do
            {:ok, Map.delete(command, :receipt_ref)}
          end
      end

    with {:ok, command} <- command do
      {:ok,
       %{
         action: action,
         command: command,
         prepared: nil,
         binding: identity(access),
         step_id: selected.id,
         run_name: run.name,
         continuation: Map.get(run, :continuation),
         question: if(action == :answer, do: question(run, selected)),
         usage_only: action == :reconcile and usage_pending?(evidence)
       }}
    end
  end

  # Only the reason is accepted from the form. Actor, scope, target, revision,
  # candidate, evidence and command ID come from the server's reviewed snapshot.
  def prepare(resolver, access, %{prepared: nil} = pending, reason) do
    with {:ok, command} <- reason(pending, reason) do
      case {pending.action, resolver.authorize_action(pending.action, access, command)} do
        {action, :ok}
        when action in [
               :cancel,
               :pause,
               :unpause,
               :rewind,
               :resolve_step,
               :reschedule_timer,
               :score_run,
               :answer,
               :reconcile,
               :cancel_effect,
               :resume,
               :retry,
               :schedule_retry,
               :cancel_retry
             ] ->
          {:ok, command}

        {decision, {:ok, receipt}}
        when decision in [:approve, :reject] and is_binary(receipt) and
               byte_size(receipt) in 1..256 ->
          {:ok, Map.put(command, :receipt_ref, receipt)}

        _ ->
          {:error, %{code: :forbidden}}
      end
    end
  rescue
    _ -> {:error, %{code: :forbidden}}
  catch
    _, _ -> {:error, %{code: :forbidden}}
  end

  def prepare(_, _, %{prepared: command}, _), do: {:ok, command}

  defp reason(%{action: action, command: command}, reason)
       when action in [:cancel, :pause, :unpause] and is_binary(reason) do
    reason = String.trim(reason)

    if String.valid?(reason) and byte_size(reason) in 1..4096,
      do: {:ok, %{command | reason: reason}},
      else: {:error, %{code: missing_reason(action)}}
  end

  defp reason(%{action: action}, _) when action in [:cancel, :pause, :unpause],
    do: {:error, %{code: missing_reason(action)}}

  # Resolving a step: the outcome, an output (JSON) for a completed one, a reason.
  defp reason(%{action: :resolve_step, command: command}, %{} = form) do
    text = String.trim(Map.get(form, "reason", ""))
    raw = String.trim(Map.get(form, "output", ""))

    with outcome when outcome in ["completed", "skipped"] <- Map.get(form, "outcome"),
         true <- (String.valid?(text) and byte_size(text) in 1..4096) or :reason,
         {:ok, output} <- output(outcome, raw) do
      command = %{command | outcome: String.to_existing_atom(outcome), reason: text}
      {:ok, if(outcome == "completed", do: Map.put(command, :output, output), else: command)}
    else
      :reason -> {:error, %{code: :reason_required}}
      {:error, _} = error -> error
      _ -> {:error, %{code: :invalid_step_output}}
    end
  end

  defp reason(%{action: :resolve_step}, _), do: {:error, %{code: :reason_required}}

  # Moving a timer: seconds from now (empty or 0: now) and a reason.
  defp reason(%{action: :reschedule_timer, command: command}, %{} = form) do
    text = String.trim(Map.get(form, "reason", ""))

    with true <- (String.valid?(text) and byte_size(text) in 1..4096) or :reason,
         {:ok, seconds} <- seconds(Map.get(form, "delay_seconds", "")) do
      {:ok, %{command | delay_ms: seconds * 1000, reason: text}}
    else
      :reason -> {:error, %{code: :reason_required}}
      _ -> {:error, %{code: :invalid_delay}}
    end
  end

  defp reason(%{action: :reschedule_timer}, _), do: {:error, %{code: :reason_required}}

  # A score: its name, a number and an optional comment.
  defp reason(%{action: :score_run, command: command}, %{} = form) do
    name = String.trim(Map.get(form, "name", ""))
    comment = String.trim(Map.get(form, "comment", ""))

    with true <- (String.valid?(name) and byte_size(name) in 1..256) or :name,
         {:ok, value} <- number(Map.get(form, "value", "")),
         true <- (String.valid?(comment) and byte_size(comment) <= 1024) or :comment do
      command = %{command | name: name, value: value}
      {:ok, if(comment == "", do: command, else: Map.put(command, :comment, comment))}
    else
      _ -> {:error, %{code: :invalid_score}}
    end
  end

  defp reason(%{action: :score_run}, _), do: {:error, %{code: :invalid_score}}

  # An answer is JSON; Loom checks it against the question's answer schema.
  defp reason(%{action: :answer, command: command}, raw) when is_binary(raw) do
    case String.trim(raw) do
      text when byte_size(text) in 1..65_536 ->
        case Jason.decode(text) do
          {:ok, nil} -> {:ok, %{command | answer: :null}}
          {:ok, value} -> {:ok, %{command | answer: value}}
          _ -> {:error, %{code: :invalid_answer}}
        end

      _ ->
        {:error, %{code: :invalid_answer}}
    end
  end

  defp reason(%{action: :answer}, _), do: {:error, %{code: :invalid_answer}}

  # A rewind's form field is an optional corrected input for its step, as JSON.
  defp reason(%{action: :rewind, command: command}, input) when is_binary(input) do
    case String.trim(input) do
      "" ->
        {:ok, command}

      text when byte_size(text) <= 65_536 ->
        case Jason.decode(text) do
          {:ok, value} ->
            {:ok, Map.put(command, :step_inputs, [%{step_id: command.step_id, input: value}])}

          _ ->
            {:error, %{code: :invalid_step_input}}
        end

      _ ->
        {:error, %{code: :invalid_step_input}}
    end
  end

  defp reason(%{command: command}, _), do: {:ok, command}

  # The open question the selected step asked, from the run snapshot.
  def question(run, %{id: step_id}) do
    Enum.find(Map.get(run, :questions) || [], &(&1.step_id == step_id))
  end

  def question(_, _), do: nil

  defp missing_reason(:cancel), do: :invalid_reason
  defp missing_reason(_), do: :reason_required

  defp number(raw) when is_binary(raw) do
    text = String.trim(raw)

    case Integer.parse(text) do
      {n, ""} ->
        {:ok, n}

      _ ->
        case Float.parse(text) do
          {f, ""} -> {:ok, f}
          _ -> :error
        end
    end
  end

  defp number(_), do: :error

  defp seconds(raw) when is_binary(raw) do
    case String.trim(raw) do
      "" ->
        {:ok, 0}

      text ->
        case Integer.parse(text) do
          {n, ""} when n in 0..31_536_000 -> {:ok, n}
          _ -> :error
        end
    end
  end

  defp seconds(_), do: :error

  defp output("skipped", _), do: {:ok, :null}
  defp output(_, ""), do: {:ok, :null}

  defp output(_, raw) when byte_size(raw) <= 65_536 do
    case Jason.decode(raw) do
      {:ok, value} -> {:ok, value}
      _ -> {:error, %{code: :invalid_step_output}}
    end
  end

  defp output(_, _), do: {:error, %{code: :invalid_step_output}}

  defp recoverable?(%{status: :uncertain, reconciliation: check}, action) do
    supported =
      case action do
        :reconcile ->
          check.supported

        :cancel_effect ->
          Map.get(check, :cancellation_supported, false) and
            Map.get(check, :cancellation_requested_at_unix_ms, :null) == :null
      end

    supported and check.status != :checking and check.checks < check.limit
  end

  defp recoverable?(evidence, :reconcile), do: usage_pending?(evidence)
  defp recoverable?(_, _), do: false

  defp usage_pending?(%{budget: %{usage_check_available: true}, reconciliation: check}),
    do: check.supported and check.status != :checking and check.checks < check.limit

  defp usage_pending?(_), do: false

  def dispatch(access, :schedule_retry, command),
    do: Loom.schedule_retry(access.instance, access.context, command)

  def dispatch(access, :cancel_retry, command),
    do: Loom.cancel_retry(access.instance, access.context, command)

  def dispatch(access, :retry, command),
    do: Loom.retry(access.instance, access.context, command)

  def dispatch(access, :resume, command),
    do: Loom.resume(access.instance, access.context, command)

  def dispatch(access, :cancel_effect, command),
    do: Loom.cancel_effect(access.instance, access.context, command)

  def dispatch(access, :reconcile, command),
    do: Loom.reconcile(access.instance, access.context, command)

  def dispatch(access, :cancel, command),
    do: Loom.cancel(access.instance, access.context, command)

  def dispatch(access, :pause, command),
    do: Loom.pause(access.instance, access.context, command)

  def dispatch(access, :unpause, command),
    do: Loom.unpause(access.instance, access.context, command)

  def dispatch(access, :rewind, command),
    do: Loom.rewind(access.instance, access.context, command)

  def dispatch(access, :resolve_step, command),
    do: Loom.resolve_step(access.instance, access.context, command)

  def dispatch(access, :score_run, command),
    do: Loom.score_run(access.instance, access.context, command)

  def dispatch(access, :reschedule_timer, command),
    do: Loom.reschedule_timer(access.instance, access.context, command)

  def dispatch(access, :answer, command),
    do: Loom.answer(access.instance, access.context, command)

  def dispatch(access, _, command), do: Loom.decide_gate(access.instance, access.context, command)

  def error(:repeated_candidate),
    do: "Repair stopped: this candidate was already considered in an earlier repair."

  def error(:no_progress),
    do: "Repair stopped: the host’s progress evidence has not changed within the allowed limit."

  def error(:repair_limit_reached),
    do: "This repair group has used all of its allowed admissions."

  def error(:repair_forbidden), do: "The host did not authorize repair using this evidence."

  def error(code) when code in [:repair_evidence_required, :repair_evidence_changed],
    do: "Repair needs current, verified progress evidence from its declared source step."

  def error(:retry_already_scheduled),
    do: "A retry is scheduled. Cancel its schedule before choosing another retry or continuation."

  def error(:retry_schedule_not_pending),
    do:
      "This retry schedule has already started, stopped or been cancelled. Review its current state."

  def error(:invalid_retry_time),
    do: "Choose a retry time in the future and before the original workflow deadline."

  def error(:retry_schedule_limit_reached),
    do: "The workflow has reached its retry schedule limit."

  def error(:attempt_not_retryable),
    do: "Retry requires a verified retry-safe observation for the latest dispatched attempt."

  def error(:incomplete_operation),
    do: "Previously dispatched work must have verified successful completion."

  def error(:outstanding_limit_reached),
    do:
      "Outstanding operation capacity is full. Review capacity or wait for existing work to settle before resuming."

  def error(:instance_budget_exhausted),
    do:
      "The instance budget cannot admit this operation. Review its budget and reservations before resuming."

  def error(:workflow_budget_exhausted),
    do:
      "The original workflow budget cannot admit this operation. This limit is fixed; cancel this hold and submit a separately reviewed workflow if needed."

  def error(:budget_history_unknown),
    do:
      "Budget history is incomplete. The host must restore accounting evidence before admission."

  def error(:reservation_not_configured),
    do: "The host must configure an operation budget reservation before admission."

  def error(:deadline_exceeded), do: "The original workflow deadline has expired."

  def error(code)
      when code in [:step_limit_reached, :attempt_limit_reached, :resume_limit_reached],
      do: "The workflow has exhausted its continuation or attempt limits."

  def error(code) when code in [:incompatible_resume_contract, :resume_contract_unavailable],
    do: "The host must restore the workflow’s original operation and policy registrations."

  def error(:cancellation_unsupported),
    do: "The host has not enabled external cancellation for this attempt."

  def error(:effect_cancellation_requested),
    do: "Cancellation was already requested. Check the outcome to inspect host evidence."

  def error(:inspection_unsupported),
    do: "The host has not enabled outcome checks for this attempt."

  def error(:incompatible_adapter),
    do: "The registered operation has changed. The host must restore a compatible inspector."

  def error(:reconciliation_in_progress),
    do: "A recovery action is already running for this attempt."

  def error(:reconciliation_busy), do: "All recovery action slots are busy. Try again shortly."

  def error(:reconciliation_limit_reached),
    do: "This attempt has reached its recovery action limit."

  def error(:invalid_reason), do: "Enter a cancellation reason (1–4096 bytes)."
  def error(:reason_required), do: "Enter a reason (1–4096 bytes)."

  def error(:invalid_step_input),
    do: "The corrected input must be valid JSON, or left empty to keep the recorded one."

  def error(:run_paused), do: "This run is already paused."

  def error(:step_not_resolvable),
    do:
      "This step is no longer waiting. Only a step waiting with no attempt running can be resolved."

  def error(:invalid_step_output),
    do:
      "Choose completed or skipped; a completed step's output must be valid JSON (or empty for null)."

  def error(:run_not_paused), do: "This run is no longer paused."

  def error(:invalid_score),
    do: "Give the score a name and a number (such as 0.8); a comment is optional (up to 1 KiB)."

  def error(:score_limit_reached), do: "This run already has 64 scores."

  def error(:invalid_delay), do: "Enter whole seconds from now, 0 to fire the timer now."

  def error(:step_not_waiting),
    do: "This step is no longer sleeping or waiting, so it has no timer to move."

  def error(:invalid_answer),
    do: "The answer must be valid JSON, such as \"yes\", 42 or {\"approved\": true}."

  def error(:answer_schema_mismatch),
    do: "The answer does not match what the question asks for. Check its answer schema."

  def error(:question_not_waiting),
    do: "This question is no longer waiting for an answer: it was answered or timed out."

  def error(:wait_expired), do: "This question timed out before the answer arrived."
  def error(:run_not_finished), do: "Only a finished run can be rewound."

  def error(:step_input_not_supported),
    do: "This step takes no input to correct. Leave the input empty to rewind from it."

  def error(:forbidden), do: "You are not authorized to perform this action."

  def error(:unavailable),
    do: "The outcome could not be confirmed. Retry uses the same command ID."

  def error(code)
      when code in [
             :stale_revision,
             :stale_gate,
             :gate_not_waiting,
             :workflow_not_active,
             :workflow_not_suspended,
             :attempt_not_reconcilable
           ],
      do: "This run changed. Review its current state and choose the action again."

  def error(_), do: "The action was not accepted. Review the run before trying again."
end
