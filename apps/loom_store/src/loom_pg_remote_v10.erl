%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Frozen v10 projection. Read tagged field names, never intern host atoms.
-module(loom_pg_remote_v10).
-export([migrate/1, inline/1]).
migrate(P) -> pages(P, first).
pages(P, After) ->
    {Clause, Args} = case After of first -> {"", []};
        {I, Id} -> {" WHERE (instance_id,attempt_id)>($1,$2)", [I, Id]} end,
    {ok, _, Rows} = loom_pg_connection:query(P,
        ["SELECT instance_id,attempt_id,payload FROM loom.attempts", Clause,
         " ORDER BY instance_id,attempt_id LIMIT 64"], Args),
    lists:foreach(fun({Instance, Attempt, B}) ->
        Remote = case inline(B) of
            collection ->
                {ok, _, [{Exists}]} = loom_pg_connection:query(P,
                    "SELECT EXISTS(SELECT 1 FROM loom.attempt_fields WHERE instance_id=$1 AND attempt_id=$2 AND field_key=$3)",
                    [Instance, Attempt, loom_pg_records:encode(remote_worker)]), Exists;
            Value -> Value
        end,
        {ok, 1} = loom_pg_connection:query(P,
            "UPDATE loom.attempts SET remote_worker=$3 WHERE instance_id=$1 AND attempt_id=$2", [Instance, Attempt, Remote])
    end, Rows),
    case Rows of [] -> ok; _ -> {LastI, LastId, _} = lists:last(Rows), pages(P, {LastI, LastId}) end.
inline(B) when byte_size(B) =< 4194304 ->
    [<<"loom-term-v1">>, [<<"t">>, [[<<"a">>, <<"execution">>] | Fields]]] = json:decode(B),
    case lists:last(Fields) of
        [<<"m">>, Pairs] -> lists:any(fun
            ([<<"t">>, [[<<"a">>, <<"remote_worker">>], _]]) -> true;
            (_) -> false end, Pairs);
        [<<"t">>, [[<<"b">>, Marker], [<<"b">>, Kind], [<<"i">>, _]]] ->
            <<"loom.pg.collection">> = base64:decode(Marker), <<"attempt-v1">> = base64:decode(Kind), collection
    end.
