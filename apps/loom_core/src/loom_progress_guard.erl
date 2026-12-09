%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Generic fixed-DAG repair admission. Hosts attest domain evidence; the engine
%% counts durable admissions and compares opaque fingerprints, never domain text.
-module(loom_progress_guard).
-include_lib("loom_store/include/loom_store.hrl").
-export([prepare/3, admit/4, envelope/4, execution_authority/3, execution_permission/3, step_projection/4, attempt_projection/1]).

prepare(P, T, Options) ->
    case maps:find(repair, loom_workflow:step(P, T#task.id)) of
        error -> {ok, none};
        {ok, Policy} ->
            Store = loom_services:store(Options),
            case source(P, Policy, Store) of
                {ok, Plan, _} ->
                    case authority(P, T#task.title, Plan, Options) of
                        ok -> {ok, Plan};
                        _ -> {error, blocked(Plan, repair_forbidden, history(P, Policy, Store))}
                    end;
                error -> {error, blocked(#{policy => Policy}, repair_evidence_required, history(P, Policy, Store))}
            end
    end.

%% Called in the same transaction that writes the operation admission. A denied
%% capacity/budget admission still consumes its repair ordinal, like attempt limits.
admit(_, _, _, none) -> {ok, #{}};
admit(P, T, Store, Plan = #{policy := Policy}) ->
    History = history(P, Policy, Store),
    case {loom_clock:now_ms() < maps:get(deadline, loom_workflow:metadata(P)), source(P, Policy, Store)} of
        {false, _} -> {repair_blocked, blocked(Plan, deadline_exceeded, History)};
        {true, {ok, Plan, #{output := Output}}} -> decide(T, Plan, History, Output);
        _ -> {repair_blocked, blocked(Plan, repair_evidence_changed, History)}
    end.

decide(_, #{decision := satisfied} = Plan, History, Output) ->
    {repair_satisfied, public(Plan#{status => satisfied, repairs_used => length(History), no_progress => 0}), Output};
decide(T, #{policy := Policy, candidate_digest := Candidate, progress_digest := Progress} = Plan, History, _) ->
    %% A technical retry of the same logical repair retains its observation but
    %% consumes another admission. It is not a new assessment of candidate progress.
    Same = [R || {Id, R} <- History, Id =:= T#task.id],
    Other = [R || {Id, R} <- History, Id =/= T#task.id],
    Latest = case Other of [] -> #{}; _ -> lists:last(Other) end,
    Stalled = case maps:get(progress_digest, Latest, undefined) =:= Progress of
        true -> maps:get(no_progress, Latest, 0) + 1; false -> 0 end,
    NoProgress = case Same of [] -> Stalled; _ -> maps:get(no_progress, lists:last(Same)) end,
    Repeated = Same =:= [] andalso lists:any(fun(R) -> maps:get(candidate_digest, R) =:= Candidate end, Other),
    Reason = case {length(History) < maps:get(max_repairs, Policy), Repeated,
            NoProgress < maps:get(max_no_progress, Policy)} of
        {false, _, _} -> repair_limit_reached;
        {_, true, _} -> repeated_candidate;
        {_, _, false} -> no_progress;
        _ -> ready
    end,
    Decision = Plan#{repairs_used => length(History), no_progress => NoProgress, reason => Reason},
    case Reason of
        ready -> {ok, #{repair => Decision#{status => admitted, repairs_used => length(History) + 1}}};
        _ -> {repair_blocked, public(Decision#{status => blocked})}
    end.

history(P, Policy, Store) ->
    Group = maps:get(group_id, Policy),
    Entries = [{E#execution.task_id, R} || E <- loom_store:workflow_records(Store, executions, P#project.id),
        #{repair := R = #{policy := #{group_id := G}, status := admitted}} <- [E#execution.result], G =:= Group],
    lists:sort(fun({_, A}, {_, B}) -> maps:get(repairs_used, A) < maps:get(repairs_used, B) end, Entries).

source(P, Policy, Store) ->
    W = loom_workflow:metadata(P), TaskId = maps:get(maps:get(evidence_step, Policy), maps:get(task_ids, W)),
    Attempts = lists:keysort(#execution.attempt, [E || E <- loom_store:workflow_records(Store, executions, P#project.id),
        E#execution.task_id =:= TaskId]),
    case {loom_store:get(Store, tasks, TaskId), lists:reverse(Attempts)} of
        {{ok, #task{status = completed}}, [#execution{id = Id, status = completed,
                result = #{intent := Envelope, operation_result := R = #{outcome := completed, receipt_ref := _, progress := Progress}}} | _]} ->
            case loom_protocol:validate_result(Envelope, R) of
                {ok, _} ->
                    {ok, Digest} = loom_protocol:digest(result, R),
                    {ok, Progress#{policy => Policy, evidence_attempt_id => Id, evidence_digest => Digest}, R};
                _ -> error
            end;
        _ -> error
    end.

authority(P, StepId, Plan = #{policy := Policy}, Options) ->
    case source(P, Policy, loom_services:store(Options)) of
        {ok, Current, Result} ->
            case maps:with(maps:keys(Current), Plan) =:= Current of
                false -> loom_workflow:error_result(repair_evidence_changed);
                true ->
                    {ok, #execution{result = #{intent := Envelope}}} = loom_store:get(loom_services:store(Options), executions, maps:get(evidence_attempt_id, Plan)),
                    W = loom_workflow:metadata(P),
                    loom_authorization:check(Options, repair, maps:get(context, W),
                        #{workflow_id => P#project.id, step_id => StepId, policy => Policy,
                            definition => maps:get(definition, W), evidence => #{envelope => Envelope, result => Result}})
            end;
        _ -> loom_workflow:error_result(repair_evidence_required)
    end.

envelope(P, #execution{task_id = TaskId, result = #{repair := Plan}}, Base, Options) ->
    Step = loom_workflow:step(P, TaskId),
    case authority(P, maps:get(id, Step), Plan, Options) of
        ok ->
            {ok, _, Result} = source(P, maps:get(policy, Plan), loom_services:store(Options)),
            Proof = (maps:with([evidence_attempt_id, candidate_digest, progress_digest], Plan))#{
                group_id => maps:get(group_id, maps:get(policy, Plan)), receipt_ref => maps:get(receipt_ref, Result)},
            {ok, Base#{repair => Proof}};
        Error -> Error
    end;
envelope(_, _, Base, _) -> {ok, Base}.

execution_permission(P, #{repair := _} = Envelope, Options) ->
    Store = loom_services:store(Options),
    {ok, #execution{task_id = TaskId, result = #{repair := Plan = #{policy := Policy}}}} =
        loom_store:get(Store, executions, maps:get(attempt_id, Envelope)),
    case source(P, Policy, Store) of
        {ok, Current, Result} ->
            case maps:with(maps:keys(Current), Plan) =:= Current of
                true ->
                    {ok, #execution{result = #{intent := Evidence}}} = loom_store:get(Store, executions, maps:get(evidence_attempt_id, Plan)),
                    W = loom_workflow:metadata(P),
                    {ok, [{repair, maps:get(context, W), #{workflow_id => P#project.id,
                        step_id => maps:get(id, loom_workflow:step(P, TaskId)), policy => Policy,
                        definition => maps:get(definition, W), evidence => #{envelope => Evidence, result => Result}}}]};
                false -> denied
            end;
        _ -> denied
    end;
execution_permission(_, _, _) -> {ok, []}.

execution_authority(P, #{repair := _} = Envelope, Options) ->
    {ok, #execution{task_id = TaskId, result = #{repair := Plan}}} = loom_store:get(loom_services:store(Options), executions, maps:get(attempt_id, Envelope)),
    authority(P, maps:get(id, loom_workflow:step(P, TaskId)), Plan, Options);
execution_authority(_, _, _) -> ok.

blocked(Plan, Reason, History) -> public(Plan#{status => blocked, reason => Reason, repairs_used => length(History), no_progress => null}).
public(#{policy := Policy} = Plan) ->
    maps:merge(Policy, maps:with([status, reason, repairs_used, no_progress, evidence_attempt_id, candidate_digest, progress_digest], Plan)).
attempt_projection(#execution{result = #{repair := Plan}}) -> public(Plan);
attempt_projection(_) -> #{status => not_applicable}.

step_projection(P, #{repair := Policy, id := StepId}, Attempts, Store) ->
    W = loom_workflow:metadata(P),
    %% A held run (delayed start, paused definition, flow control) has no tasks yet.
    History = case loom_store:get(Store, tasks, maps:get(StepId, maps:get(task_ids, W))) of
        {ok, T} -> T#task.execution_history;
        _ -> []
    end,
    Decision = case lists:reverse(History) of
        [#{repair_decision := D} | _] -> D;
        _ -> case lists:reverse(Attempts) of
            [#execution{result = #{repair := R}} | _] -> public(R);
            _ -> Policy#{status => waiting, repairs_used => length(history(P, Policy, Store)), no_progress => null}
        end
    end,
    #{repair => Decision};
step_projection(_, _, _, _) -> #{}.
