%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Schema 19 adds the per-run discovery columns (history_floor, archived,
%% retry_scheduled). New writes fill them from the record; this backfills runs
%% written before the upgrade. Runs inside the migration transaction.
%%
%% Only runs whose stored record names one of the three keys can need a value
%% other than the column default, so only those are read. Their payload is read
%% as the codec's tagged JSON, never decoded into terms: no atom is created and
%% no host payload is interpreted.
-module(loom_pg_discovery_v19).
-include("loom_store.hrl").
-export([migrate/1, flags/1]).

-define(KEYS, [<<"event_history_floor">>, <<"archive_digest">>, <<"retry_schedule">>]).

migrate(P) -> page(P, first).

page(P, After) ->
    {Clause, Args} = case After of
        first -> {"", []};
        {I, W} -> {" AND (instance_id,workflow_id)>($4,$5)", [I, W]}
    end,
    Probes = [iolist_to_binary(json:encode([<<"a">>, K])) || K <- ?KEYS],
    {ok, _, Rows} = loom_pg_connection:query(P,
        ["SELECT instance_id,workflow_id,payload FROM loom.workflows WHERE (position($1::bytea in payload)>0 "
         "OR position($2::bytea in payload)>0 OR position($3::bytea in payload)>0)", Clause,
         " ORDER BY instance_id,workflow_id LIMIT 64"], Probes ++ Args),
    lists:foreach(fun({I, W, Payload}) ->
        {Floor, Archived, Scheduled} = flags(Payload),
        {ok, 1} = loom_pg_connection:query(P,
            "UPDATE loom.workflows SET history_floor=$3,archived=$4,retry_scheduled=$5 "
            "WHERE instance_id=$1 AND workflow_id=$2", [I, W, Floor, Archived, Scheduled])
    end, Rows),
    case Rows of
        [] -> ok;
        _ -> {LastI, LastW, _} = lists:last(Rows), page(P, {LastI, LastW})
    end.

%% {HistoryFloor, Archived, RetryScheduled} of a stored run record, as
%% loom_pg_records:row/3 derives them from the native record.
flags(Payload) ->
    [<<"loom-term-v1">>, [<<"t">>, Fields]] = json:decode(Payload),
    Workflow = field(<<"workflow">>, lists:nth(#project.planning_context, Fields), #{}),
    Floor = case field(<<"event_history_floor">>, Workflow, missing) of
        [<<"i">>, N] when is_integer(N), N >= 0 -> N;
        _ -> 0
    end,
    Scheduled = case field(<<"retry_schedule">>, Workflow, missing) of
        missing -> false;
        Schedule -> field(<<"command">>, Schedule, missing) =/= missing
    end,
    {Floor, field(<<"archive_digest">>, Workflow, missing) =/= missing, Scheduled}.

%% The value under an atom key of a tagged map, or Default.
field(Key, [<<"m">>, Pairs], Default) ->
    case [V || [<<"t">>, [[<<"a">>, K], V]] <- Pairs, K =:= Key] of
        [V] -> V;
        [] -> Default
    end;
field(_, _, Default) -> Default.
