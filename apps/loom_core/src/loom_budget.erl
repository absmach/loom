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
    Entry = maps:get({maps:get(operation, Step), maps:get(operation_version, Step)}, maps:get(operations, Options)),
    Reserve = maps:get(reserve_microunits, Entry, undefined),
    Attempts = loom_store:list(Store, executions),
    Unknown = lists:any(fun(E) -> charge(E) =:= unknown end, Attempts),
    Reason = case {Reserve, Unknown} of
        {undefined, _} -> reservation_not_configured;
        {_, true} -> budget_history_unknown;
        _ ->
            Global = lists:sum([charge(E) || E <- Attempts]),
            Local = lists:sum([charge(E) || E <- Attempts, E#execution.project_id =:= P#project.id]),
            case {Global + Reserve =< Limit, Local + Reserve =< WorkflowLimit} of
                {false, _} -> instance_budget_exhausted;
                {_, false} -> workflow_budget_exhausted;
                _ -> admitted
            end
    end,
    {Reason =:= admitted, #{budget => #{reason => Reason, reserved_microunits => Reserve,
        limit_microunits => Limit, workflow_limit_microunits => WorkflowLimit}}}.

charge(#execution{result = #{budget := #{reason := Reason}}}) when Reason =/= admitted -> 0;
charge(#execution{result = #{capacity := #{reserved := false}}}) -> 0;
charge(#execution{result = #{budget_usage := _} = R}) -> effective_usage(R);
charge(E = #execution{result = #{budget := #{reserved_microunits := Reserved}}}) ->
    case undispatched(E) of true -> 0; false -> Reserved end;
charge(E) -> case undispatched(E) of true -> 0; false -> unknown end.

undispatched(#execution{status = Status, result = R}) ->
    not lists:member(Status, [queued, running]) andalso
        maps:is_key(capacity, R) andalso not maps:is_key(intent, R).

envelope(#execution{result = #{budget := #{reason := admitted, reserved_microunits := N}}}) ->
    #{budget => #{reserved_microunits => N}};
envelope(_) -> #{}.

%% Only a correlated terminal result with separately verified usage may settle.
%% Callers have already validated result identity and outcome authority.
verified(#{budget := _} = Envelope, #{usage_microunits := N, receipt_ref := _, outcome := Outcome} = Result, Options, Context)
        when Outcome =:= completed; Outcome =:= failed; Outcome =:= cancelled; Outcome =:= safely_retryable ->
    case loom_authorization:check(Options, settle_usage, Context, Envelope#{result => Result}) of
        ok -> #{budget_usage => N, budget_receipt => maps:get(receipt_ref, Result)};
        _ -> #{}
    end;
verified(_, _, _, _) -> #{}.

%% The first verified settlement is immutable. Later evidence can settle the
%% operation, but changing its accounting requires an explicit correction.
first_usage(#{budget_usage := _}, _) -> #{};
first_usage(_, Usage) -> Usage.

effective_usage(R) ->
    case maps:get(budget_corrections, R, []) of
        [] -> maps:get(budget_usage, R, null);
        Corrections -> maps:get(usage_microunits, lists:last(Corrections))
    end.

pending(E = #execution{status = Status, result = R}) ->
    lists:member(Status, [completed, failed, cancelled, superseded]) andalso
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
