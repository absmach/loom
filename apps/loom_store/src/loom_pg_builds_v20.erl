%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Schema 20 adds attempts.worker_build, the build of the worker that claimed a
%% remote attempt. New writes fill it from the record; this backfills attempts
%% written before the upgrade. Runs inside the migration transaction.
%%
%% Only remote attempts are read, as the codec's tagged JSON: no atom is created
%% and no host payload is interpreted.
-module(loom_pg_builds_v20).
-export([migrate/1, inline/1]).

migrate(P) -> page(P, first).

page(P, After) ->
    {Clause, Args} = case After of
        first -> {"", []};
        {I, A} -> {" AND (instance_id,attempt_id)>($1,$2)", [I, A]}
    end,
    {ok, _, Rows} = loom_pg_connection:query(P,
        ["SELECT instance_id,attempt_id,payload FROM loom.attempts WHERE remote_worker", Clause,
         " ORDER BY instance_id,attempt_id LIMIT 64"], Args),
    lists:foreach(fun({Instance, Attempt, Payload}) ->
        Build = case inline(Payload) of
            collection -> field(P, Instance, Attempt);
            Value -> Value
        end,
        case Build of
            null -> ok;
            _ ->
                {ok, 1} = loom_pg_connection:query(P,
                    "UPDATE loom.attempts SET worker_build=$3 WHERE instance_id=$1 AND attempt_id=$2",
                    [Instance, Attempt, Build])
        end
    end, Rows),
    case Rows of
        [] -> ok;
        _ -> {LastI, LastA, _} = lists:last(Rows), page(P, {LastI, LastA})
    end.

%% A large attempt keeps each result field in its own row.
field(P, Instance, Attempt) ->
    {ok, _, Rows} = loom_pg_connection:query(P,
        "SELECT payload FROM loom.attempt_fields WHERE instance_id=$1 AND attempt_id=$2 AND field_key=$3",
        [Instance, Attempt, loom_pg_records:encode(remote_worker)]),
    case Rows of
        [{B}] -> [<<"loom-term-v1">>, Remote] = json:decode(B), build(Remote);
        [] -> null
    end.

%% The claiming build of a stored attempt (null: none), as loom_pg_records:row/3
%% derives it, or `collection` when its fields are stored apart.
inline(Payload) ->
    [<<"loom-term-v1">>, [<<"t">>, [[<<"a">>, <<"execution">>] | Fields]]] = json:decode(Payload),
    case lists:last(Fields) of
        [<<"m">>, _] = Result -> build(value(<<"remote_worker">>, Result));
        [<<"t">>, [[<<"b">>, Marker], [<<"b">>, Kind], [<<"i">>, _]]] ->
            <<"loom.pg.collection">> = base64:decode(Marker), <<"attempt-v1">> = base64:decode(Kind), collection
    end.

build(Remote) ->
    case value(<<"worker_build">>, Remote) of
        [<<"b">>, Build] -> base64:decode(Build);
        _ -> null
    end.

%% The value under an atom key of a tagged map, or missing.
value(Key, [<<"m">>, Pairs]) ->
    case [V || [<<"t">>, [[<<"a">>, K], V]] <- Pairs, K =:= Key] of
        [V] -> V;
        [] -> missing
    end;
value(_, _) -> missing.
