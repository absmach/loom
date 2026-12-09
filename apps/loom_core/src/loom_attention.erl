%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Unresolved issues are projections of current durable state, not another state
%% machine. Discovery uses the scope/status index, never the creation window or
%% event history. Policy callbacks stay outside retryable store transactions.
-module(loom_attention).
-include_lib("loom_store/include/loom_store.hrl").
-export([query/3]).
-define(MAX_TIME, 9007199254740991).

query(Instance, Context, Query) ->
    case loom_workflow:boundary(attention_query, Context, Query) of
        ok ->
            Options = loom_instance:options(Instance),
            case loom_authorization:check(Options, list, Context, Query) of
                ok -> discover(Options, Context, Query);
                Error -> Error
            end;
        Error -> Error
    end.

discover(Options, Context, Query) ->
    Store = loom_services:store(Options),
    case loom_store:workflow_query_finishes(Store, maps:get(scope, Context),
            [active, cancelling, suspended], 0, ?MAX_TIME, maps:get(scan_limit, Query, 10000)) of
        {ok, Candidates} ->
            Ids = [P#project.id || P <- Candidates, readable(Options, Context, P#project.id)],
            Snapshot = loom_store:read_transaction(Store, fun() ->
                Projects = [P || Id <- Ids, {ok, P} <- [loom_workflow:lookup(Options, Context, Id)],
                    lists:member(P#project.status, [active, cancelling, suspended])],
                case loom_store:workflow_executions(Store, [P#project.id || P <- Projects],
                        maps:get(attempt_scan_limit, Query, 10000)) of
                    {ok, Attempts} ->
                        ByRun = lists:foldl(fun(E, Acc) -> maps:update_with(E#execution.project_id,
                            fun(Rows) -> [E | Rows] end, [E], Acc) end, #{}, Attempts),
                        {ok, [{P#project.id, issues(P, maps:get(P#project.id, ByRun, []), Options)} || P <- Projects],
                            loom_clock:now_ms()};
                    Error -> Error
                end
            end),
            case Snapshot of
                {ok, Groups, AsOf} ->
                    %% Recheck after the snapshot as well: revocation must remove
                    %% rows and counts, including on later pages and polls.
                    Visible = lists:append([Rows || {Id, Rows} <- Groups, readable(Options, Context, Id)]),
                    case loom_authorization:check(Options, list, Context, Query) of
                        ok -> page(Visible, Options, Context, Query, AsOf);
                        Error -> Error
                    end;
                {error, Reason} -> loom_workflow:error_result(Reason)
            end;
        {error, Reason} -> loom_workflow:error_result(Reason)
    end.

readable(Options, Context, Id) ->
    ok =:= loom_authorization:check(Options, read, Context, #{workflow_id => Id}).

issues(P, Attempts, Options) ->
    W = loom_workflow:metadata(P),
    Summary = loom_workflow:summary(P),
    Base = maps:with([workflow_id, name, host_run_id, status, revision, created_at_unix_ms], Summary),
    Steps = maps:get(task_ids, W),
    %% A suspended workflow needs recovery before its gates can be acted on.
    Approvals = case P#project.status of
        active -> [issue(Base, approval_needed, Step, null,
                maps:get(started_at_unix_ms, Wait), maps:get(occurrence, Wait)) ||
            {Step, Task} <- maps:to_list(Steps), maps:get(Task, maps:get(statuses, W), undefined) =:= waiting_gate,
            Wait <- [loom_wait_timing:projection(W, Task, approval)]];
        _ -> []
    end,
    Uncertain = [attempt_issue(Base, Step, E) || E <- Attempts, E#execution.status =:= uncertain,
        {Step, Task} <- maps:to_list(Steps), Task =:= E#execution.task_id],
    Holds = [(issue(Base, maps:get(kind, H), maps:get(step_id, H), maps:get(attempt_id, H),
        maps:get(since_unix_ms, H), null))#{admission_reason => maps:get(reason, H),
            current_reason => maps:get(current_reason, H)} || H <- loom_admission_hold:holds(P, Options)],
    Recovery = case {P#project.status, Uncertain, Holds} of
        {suspended, [], []} -> [issue(Base, recovery_required, null, null, maps:get(suspended_at, W, null), null)];
        _ -> []
    end,
    Approvals ++ Uncertain ++ Holds ++ Recovery.

attempt_issue(Base, Step, E) ->
    R = loom_reconciler:projection(E),
    Cancelled = maps:get(cancellation_requested_at_unix_ms, R),
    Kind = case {Cancelled, maps:get(status, R), maps:get(outcome, R)} of
        {Time, _, _} when is_integer(Time) -> cleanup_unconfirmed;
        {_, checked, safely_retryable} -> recovery_required;
        _ -> outcome_unknown
    end,
    Since = case Kind of
        cleanup_unconfirmed -> Cancelled;
        recovery_required -> maps:get(checked_at_unix_ms, R);
        outcome_unknown -> nullable(E#execution.finished_at)
    end,
    (issue(Base, Kind, Step, E#execution.id, Since, null))#{
        reconciliation_status => maps:get(status, R), reconciliation_outcome => maps:get(outcome, R)}.

issue(Base, Kind, Step, Attempt, Since, Occurrence) ->
    Id = binary:encode_hex(crypto:hash(sha256, term_to_binary(
        {maps:get(workflow_id, Base), Kind, Step, Attempt, Occurrence}, [deterministic])), lowercase),
    Base#{issue_id => Id, kind => Kind, step_id => Step, attempt_id => Attempt,
        since_unix_ms => Since, occurrence => Occurrence}.
nullable(undefined) -> null;
nullable(Value) -> Value.

page(Issues, Options, Context, Query, AsOf) ->
    Kind = maps:get(kind, Query, all),
    Binding = binary:encode_hex(crypto:hash(sha256, term_to_binary(
        {maps:get(instance_id, Options), Context, Kind}, [deterministic])), lowercase),
    case decode(maps:get(cursor, Query, <<>>), Binding) of
        {ok, Boundary} ->
            Counts = maps:from_list([{K, length([I || I <- Issues, maps:get(kind, I) =:= K])} ||
                K <- [approval_needed, outcome_unknown, recovery_required, cleanup_unconfirmed, capacity_blocked, budget_blocked]]),
            Matching = [I || I <- Issues, Kind =:= all orelse maps:get(kind, I) =:= Kind],
            Remaining = lists:sort(fun(A, B) -> key(A) < key(B) end,
                [I || I <- Matching, Boundary =:= first orelse key(I) > Boundary]),
            Rows = lists:sublist(Remaining, maps:get(limit, Query)),
            Cursor = case Rows of
                [] -> maps:get(cursor, Query, <<>>);
                _ -> {Time, Id} = key(lists:last(Rows)),
                    base64:encode(iolist_to_binary(json:encode(#{time => Time, id => Id, binding => Binding})))
            end,
            Result = #{schema_version => 1, issues => Rows, counts => Counts,
                total_issues => length(Issues), matching_issues => length(Matching),
                as_of_unix_ms => AsOf, next_cursor => Cursor, has_more => length(Remaining) > length(Rows)},
            case iolist_size(json:encode(Result)) =< 1048576 of
                true -> {ok, Result}; false -> loom_workflow:error_result(output_limit_exceeded)
            end;
        Error -> Error
    end.
key(I) -> {case maps:get(since_unix_ms, I) of null -> ?MAX_TIME; Time -> Time end, maps:get(issue_id, I)}.
decode(<<>>, _) -> {ok, first};
decode(Cursor, Binding) ->
    try json:decode(base64:decode(Cursor)) of
        #{<<"time">> := Time, <<"id">> := Id, <<"binding">> := Binding} = Value
            when map_size(Value) =:= 3, is_integer(Time), Time >= 0, Time =< ?MAX_TIME,
                is_binary(Id), byte_size(Id) =:= 64 -> {ok, {Time, Id}};
        _ -> loom_workflow:error_result(invalid_cursor)
    catch _:_ -> loom_workflow:error_result(invalid_cursor) end.
