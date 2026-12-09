%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Opt-in, ephemeral API measurements. Fixed keys only; no payloads, callbacks,
%% background processes or durable writes on the observation path.
-module(loom_telemetry).
-export([new/1, span/3, query/2]).

new(false) -> undefined;
new(true) ->
    Table = ets:new(loom_api_metrics, [public, set, {write_concurrency, true}]),
    true = ets:insert(Table, [list_to_tuple([Key | lists:duplicate(15, 0)]) || Key <- keys()]),
    #{table => Table, started_at_unix_ms => loom_clock:now_ms()}.

keys() -> [submission, gate_decision, cancel, reconcile, cancel_effect, resume, retry,
    schedule_retry, cancel_retry, correct_usage, workflow_get, attempt_get, activity_query, span_query, child_run_query,
    query, workflow_list, workflow_aggregate, workflow_history, executor_list].
bounds() -> [100, 500, 1000, 5000, 10000, 50000, 100000, 500000, 1000000, 5000000].

span(Options, Key, Fun) ->
    loom_trace:span(maps:get(tracing, Options, false), undefined,
        <<"loom.", (atom_to_binary(Key))/binary>>, parent,
        fun() -> measured(Options, Key, Fun) end).

measured(#{telemetry := #{table := Table}}, Key, Fun) ->
    Started = erlang:monotonic_time(microsecond),
    try Fun() of
        Result ->
            Outcome = case Result of {ok, _} -> ok; _ -> error end,
            record(Table, Key, Outcome, Started), Result
    catch Class:Reason:Stack ->
        record(Table, Key, exception, Started), erlang:raise(Class, Reason, Stack)
    end;
measured(_, _, Fun) -> Fun().

record(Table, Key, Outcome, Started) ->
    Duration = max(0, erlang:monotonic_time(microsecond) - Started),
    Bucket = 6 + length([N || N <- bounds(), N < Duration]),
    Error = case Outcome of error -> [{3, 1}]; exception -> [{4, 1}]; _ -> [] end,
    %% One atomic row update keeps count, sum, outcomes and histogram consistent.
    %% Missing/deleted tables or unknown internal keys cannot change an API result.
    Updates = [{Position, N, 9007199254740991, 9007199254740992}
        || {Position, N} <- [{2, 1}, {5, Duration}, {Bucket, 1}] ++ Error],
    try ets:update_counter(Table, Key, Updates), ok
    catch _:_ -> ok end.

query(Options, Context) ->
    Resource = #{instance_id => maps:get(instance_id, Options)},
    case loom_authorization:check(Options, observe_telemetry, Context, Resource) of
        ok ->
            View = snapshot(maps:get(telemetry, Options, undefined)),
            case loom_authorization:check(Options, observe_telemetry, Context, Resource) of
                ok -> {ok, View};
                Error -> Error
            end;
        Error -> Error
    end.

snapshot(undefined) -> empty(not_configured);
snapshot(#{table := Table, started_at_unix_ms := Started}) ->
    try
        Rows = [begin [Row] = ets:lookup(Table, Key), Row end || Key <- keys()],
        Values = lists:append([tl(tuple_to_list(Row)) || Row <- Rows]),
        Safe = lists:all(fun(N) -> is_integer(N) andalso N >= 0 andalso N =< 9007199254740991 end, Values),
        case Safe of
            true -> #{schema_version => 1, status => available, started_at_unix_ms => Started,
                as_of_unix_ms => loom_clock:now_ms(),
                series => [project(Row) || Row <- Rows]};
            false -> empty(counter_limit_exceeded)
        end
    catch _:_ -> empty(unavailable) end.

empty(Status) -> #{schema_version => 1, status => Status, started_at_unix_ms => null,
    as_of_unix_ms => loom_clock:now_ms(), series => []}.

project(Row) ->
    [Key, Count, Errors, Exceptions, Sum | Counts] = tuple_to_list(Row),
    {Category, Operation} = label(Key),
    {Buckets, _} = lists:mapfoldl(fun({Bound, N}, Acc) ->
        Total = Acc + N, {#{le_us => Bound, count => Total}, Total}
    end, 0, lists:zip(bounds() ++ [infinity], Counts)),
    #{category => Category, operation => Operation, count => Count,
        ok_count => Count - Errors - Exceptions, error_count => Errors, exception_count => Exceptions,
        duration_sum_us => Sum, mean_duration_us => case Count of 0 -> null; _ -> Sum div Count end,
        duration_buckets => Buckets}.

label(submission) -> {control, submit};
label(gate_decision) -> {control, decide_gate};
label(workflow_get) -> {query, get};
label(attempt_get) -> {query, attempt};
label(activity_query) -> {query, activity};
label(span_query) -> {query, spans};
label(child_run_query) -> {query, child_runs};
label(query) -> {query, events};
label(workflow_list) -> {query, list};
label(workflow_aggregate) -> {query, aggregate};
label(workflow_history) -> {query, history};
label(executor_list) -> {query, executors};
label(Key) -> {control, Key}.
