%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Integer microunit accounting. Attempts own both reservations and verified usage.
%% A completed operation without verified usage does not mean zero cost.
-module(loom_budget).
-include_lib("loom_store/include/loom_store.hrl").
-export([admit/4, envelope/1, verified/4, projection/1, pending/1, effective_usage/1, first_usage/2]).

admit(Store, P, T, Options) ->
    case loom_budget_control:limit(Options) of
        undefined -> {true, #{}};
        Limit -> admit_enabled(Store, P, T, Options, Limit)
    end.

admit_enabled(Store, P, T, Options, Limit) ->
    W = loom_workflow:metadata(P),
    WorkflowLimit = maps:get(max_cost_microunits, maps:get(limits, maps:get(definition, W))),
    Step = loom_workflow:step(P, T#task.id),
    {ok, Entry} = loom_operations:find({maps:get(operation, Step), maps:get(operation_version, Step)}, Options),
    Reserve = maps:get(reserve_microunits, Entry, undefined),
    #{unknown := Unknown, global := Global, workflow := Local} = loom_store:budget_totals(Store, P#project.id),
    Ancestors = tl(loom_call_usage:ancestors(Store, P)),
    ParentAllows = lists:all(fun(A) ->
        LimitA = maps:get(max_cost_microunits, maps:get(limits, maps:get(definition, loom_workflow:metadata(A)))),
        loom_children:open_ancestor(A) andalso is_integer(Reserve) andalso
            maps:get(workflow, loom_store:budget_totals(Store, A#project.id)) + Reserve =< LimitA
    end, Ancestors),
    Reason = case {Reserve, Unknown} of
        {undefined, _} -> reservation_not_configured;
        {_, true} -> budget_history_unknown;
        _ ->
            case {Global + Reserve =< Limit, Local + Reserve =< WorkflowLimit, ParentAllows} of
                {false, _, _} -> instance_budget_exhausted;
                {_, false, _} -> workflow_budget_exhausted;
                {_, _, false} -> ancestor_budget_exhausted;
                _ -> admitted
            end
    end,
    {Reason =:= admitted, #{budget => #{reason => Reason, reserved_microunits => Reserve,
        limit_microunits => Limit, workflow_limit_microunits => WorkflowLimit}}}.


undispatched(#execution{status = Status, result = R}) ->
    not lists:member(Status, [queued, running]) andalso
        maps:is_key(capacity, R) andalso not maps:is_key(intent, R).

envelope(#execution{result = #{budget := #{reason := admitted, reserved_microunits := N}}}) ->
    #{budget => #{reserved_microunits => N}};
envelope(_) -> #{}.

%% Only a correlated terminal result with separately verified usage may settle.
%% Callers have already validated result identity and outcome authority.
verified(#{budget := _} = Envelope, #{usage_microunits := N, receipt_ref := _, outcome := Outcome} = Result, Options, Context)
        when Outcome =:= completed; Outcome =:= failed; Outcome =:= cancelled; Outcome =:= safely_retryable;
             Outcome =:= yielded ->
    case loom_authorization:check(Options, settle_usage, Context, Envelope#{result => Result}) of
        ok -> #{budget_usage => N, budget_receipt => maps:get(receipt_ref, Result)};
        _ -> #{}
    end;
verified(_, _, _, _) -> #{}.

%% The first verified settlement is immutable. Later evidence can settle the
%% operation, but changing its accounting requires an explicit correction.
first_usage(#{budget_usage := _}, _) -> #{};
first_usage(_, Usage) -> Usage.

effective_usage(R) -> loom_store_accounting:effective_usage(R).

pending(E = #execution{status = Status, result = R}) ->
    lists:member(Status, [completed, failed, cancelled, superseded, yielded]) andalso
        maps:is_key(budget, R) andalso maps:is_key(intent, R) andalso
        not maps:is_key(budget_usage, R) andalso not undispatched(E).

projection(E = #execution{result = #{budget := B} = R}) ->
    Used = effective_usage(R), Reserved = maps:get(reserved_microunits, B),
    Status = case maps:get(reason, B) of
        admitted -> case {Used, undispatched(E)} of
            {null, true} -> released;
            {null, false} -> reserved;
            {N, _} when N > Reserved -> overrun;
            _ -> settled
        end;
        _ -> denied
    end,
    #{status => Status, reason => maps:get(reason, B), usage_microunits => Used,
        original_usage_microunits => maps:get(budget_usage, R, null),
        correction_count => length(maps:get(budget_corrections, R, [])), correction_limit => 32,
        reserved_microunits => case Reserved of undefined -> null; _ -> Reserved end,
        limit_at_admission => maps:get(limit_microunits, B),
        workflow_limit => maps:get(workflow_limit_microunits, B), usage_check_available => pending(E)};
projection(_) -> #{status => not_configured, usage_microunits => null, usage_check_available => false}.
