%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Absolute, unverified counters for one attempt. Generic names/units only.
%% The retained report shares the attempt's activity row but not its rolling list.
-module(loom_measurements).
-include_lib("loom_store/include/loom_store.hrl").
-export([invoke/6, projection/2, workflow/4]).

invoke(Function, Module, Envelope, OperationOptions, Options, Context) ->
    Owner = self(), Token = make_ref(), put(Token, active),
    Report = fun(Value) ->
        case self() =:= Owner andalso get(Token) =:= active of
            true -> record(Envelope, Value, Options, Context);
            false -> loom_workflow:error_result(forbidden)
        end
    end,
    try loom_activity:invoke(Function, Module, Envelope,
        OperationOptions#{loom_measurements => Report}, Options, Context)
    after erase(Token) end.

record(Envelope, Value, Options, Context) ->
    case loom_protocol:validate(measurement_report, Value) of
        {error, _} -> loom_workflow:error_result(invalid_measurements);
        {ok, _} ->
            case loom_authorization:check(Options, report_measurements, Context, Envelope#{measurements => Value}) of
                ok ->
                    Store = loom_services:store(Options),
                    Normal = Value#{counters => lists:sort(maps:get(counters, Value))},
                    Result = loom_store:transaction(Store, fun() ->
                        case active(Store, Envelope) of
                            true -> save(Store, maps:get(attempt_id, Envelope), Normal);
                            false -> loom_workflow:error_result(forbidden)
                        end
                    end),
                    ok = loom_store:sync(Store), Result;
                _ -> loom_workflow:error_result(forbidden)
            end
    end.

active(Store, Envelope) ->
    case {loom_store:get(Store, projects, maps:get(workflow_id, Envelope)),
          loom_store:get(Store, executions, maps:get(attempt_id, Envelope))} of
        {{ok, #project{status = active}}, {ok, #execution{status = running, result = #{intent := Envelope}}}} -> true;
        _ -> false
    end.

history(Store, Id) ->
    case loom_store:get(Store, activity, Id) of
        {ok, #activity{data = Data}} -> Data;
        {error, not_found} -> #{entries => [], next_sequence => 1}
    end.

save(Store, Id, Report) ->
    History = history(Store, Id), {ok, Digest} = loom_protocol:digest(measurement_report, Report),
    case maps:is_key(measurements, maps:get(attempt_report, History, #{})) of
        true -> loom_workflow:error_result(report_revision_required);
        false -> save_legacy(Store, Id, Report, History, Digest)
    end.

save_legacy(Store, Id, Report, History, Digest) ->
    case maps:get(measurement, History, undefined) of
        #{status := conflict} -> loom_workflow:error_result(measurement_conflict);
        #{digest := Digest} -> {ok, #{schema_version => 1, digest => Digest, duplicate => true}};
        undefined ->
            Measurement = Report#{digest => Digest, reported_at_unix_ms => loom_clock:now_ms()},
            ok = loom_store:put(Store, activity, #activity{id = Id, data = History#{measurement => Measurement}}),
            {ok, #{schema_version => 1, digest => Digest, duplicate => false}};
        Existing ->
            Conflict = Existing#{status => conflict, conflicting_digest => Digest},
            ok = loom_store:put(Store, activity, #activity{id = Id, data = History#{measurement => Conflict}}),
            loom_workflow:error_result(measurement_conflict)
    end.

projection(Store, Id) ->
    Data = history(Store, Id),
    Effective = maps:get(measurements, maps:get(attempt_report, Data, #{}), maps:get(measurement, Data, undefined)),
    case Effective of
        undefined -> #{schema_version => 1, status => missing, counters => []};
        #{status := conflict} = M -> M#{counters => []};
        M -> M
    end.

%% Caller has authorized this workflow. Recheck ownership inside the coherent
%% indexed read; never run host authorization in a retryable transaction.
workflow(Project, Options, Context, Query) ->
    Store = loom_services:store(Options), Id = Project#project.id,
    loom_store:read_transaction(Store, fun() ->
        case loom_workflow:lookup(Options, Context, Id) of
            {ok, Current} ->
                case loom_store:workflow_executions(Store, [Id], maps:get(attempt_scan_limit, Query, 10000)) of
                    {ok, Attempts} -> aggregate(Store, Current, Attempts, Options, Context, Query);
                    {error, Reason} -> #{schema_version => 1, status => Reason}
                end;
            _ -> #{schema_version => 1, status => workflow_changed}
        end
    end).

aggregate(Store, Project, Attempts, Options, Context, Query) ->
    Metrics = maps:get(metrics, Query),
    Reports = [{E, projection(Store, E#execution.id)} || E <- Attempts],
    Rows = [metric(M, Reports) || M <- Metrics],
    case lists:any(fun(R) -> maps:get(reported_value, R) > 9007199254740991 end,
            [R || R <- Rows, is_integer(maps:get(reported_value, R))]) of
        true -> #{schema_version => 1, status => amount_limit_exceeded};
        false ->
            Aggregate = #{schema_version => 1, status => available, total_attempts => length(Attempts),
                as_of_unix_ms => loom_clock:now_ms(), metrics => Rows},
            case maps:get(include_contributors, Query, false) of
                false -> Aggregate;
                true -> contributors(Project, Reports, Options, Context, Query, Aggregate)
            end
    end.

contributors(Project, Reports, Options, Context, Query, Aggregate) ->
    Steps = maps:from_list([{Task, Step} || {Step, Task} <- maps:to_list(maps:get(task_ids, loom_workflow:metadata(Project)))]),
    Contributors = [#{workflow_id => E#execution.project_id, step_id => maps:get(E#execution.task_id, Steps),
        attempt_id => E#execution.id, number => E#execution.attempt, status => E#execution.status,
        measurements => Report} || {E, Report} <- Reports],
    Binding = {maps:get(instance_id, Options), Context, Project#project.id, maps:get(metrics, Query)},
    loom_contributors:page(Contributors, Binding, Query, Aggregate, true).

metric(#{name := Name, unit := Unit} = Metric, Reports) ->
    Initial = #{reported_count => 0, unknown_count => 0, not_applicable_count => 0,
        pending_count => 0, conflict_count => 0, reported_value => 0},
    Counts = lists:foldl(fun({E, Report}, Acc) ->
        Pending = lists:member(E#execution.status, [queued, running, uncertain]),
        A = case Pending of true -> inc(pending_count, Acc); false -> Acc end,
        case Report of
            #{status := not_applicable} -> inc(not_applicable_count, A);
            #{status := reported, counters := Counters} ->
                case [V || #{name := N, unit := U, value := V} <- Counters, N =:= Name, U =:= Unit] of
                    [V] -> (inc(reported_count, A))#{reported_value => maps:get(reported_value, A) + V};
                    [] -> inc(unknown_count, A)
                end;
            #{status := conflict} -> inc(conflict_count, inc(unknown_count, A));
            _ -> inc(unknown_count, A)
        end
    end, Initial, Reports),
    Complete = maps:get(unknown_count, Counts) =:= 0 andalso maps:get(pending_count, Counts) =:= 0,
    Sum = maps:get(reported_value, Counts),
    maps:merge(Metric, Counts#{complete => Complete,
        reported_value => case maps:get(reported_count, Counts) of 0 -> null; _ -> Sum end,
        total_value => case Complete of true -> Sum; false -> null end}).

inc(Key, M) -> maps:update_with(Key, fun(N) -> N + 1 end, M).
