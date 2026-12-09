%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Physical PostgreSQL representation only. The native record contract keeps
%% complete lists/maps, hydrated in the parent's fenced transaction snapshot.
-module(loom_pg_collections).
-include("loom_store.hrl").
-export([split/1, save/3, hydrate/2]).

split(T = #task{execution_history = History}) when is_list(History) ->
    {T#task{execution_history = marker(<<"history-v1">>, length(History))},
        {history, T#task.id, lists:zip(lists:seq(1, length(History)), History)}};
split(P = #project{planning_context = #{workflow := #{commands := Commands} = W} = C}) ->
    true = is_map(Commands),
    {P#project{planning_context = C#{workflow := W#{commands => marker(<<"commands-v1">>, map_size(Commands))}}},
        {commands, P#project.id, lists:sort(maps:to_list(Commands))}};
split(E = #execution{result = R}) when is_map(R) ->
    case loom_pg_codec:encode(E) of
        {ok, _} -> {E, {attempt, E#execution.id, []}};
        {error, _} ->
            {E#execution{result = marker(<<"attempt-v1">>, map_size(R))},
                {attempt, E#execution.id, lists:sort([{loom_pg_records:encode(K), V} || {K, V} <- maps:to_list(R)])}}
    end;
split(R) -> {R, none}.

%% Tuples cannot collide with a native command/result map, including a legal
%% command ID named "loom.pg.collection" in an older inline workflow.
marker(Kind, N) -> {<<"loom.pg.collection">>, Kind, N}.

save(_, _, none) -> ok;
save(H, Instance, {Kind, Id, Entries}) ->
    {Table, Parent, Key} = names(Kind),
    %% Compare short hashes rather than transferring unchanged large results
    %% on every native task/status write. Hashes only optimize; SQL retains the
    %% exact encoded evidence. All discovery and writes share one transaction.
    Existing = maps:from_list(page(H, Instance, Kind, Id, "sha256(payload)", first)),
    Wanted = maps:from_list(Entries),
    lists:foreach(fun({K, Value}) ->
        B = loom_pg_records:encode(Value),
        case maps:get(K, Existing, missing) =:= crypto:hash(sha256, B) of
            true -> ok;
            false ->
                {ok, 1} = loom_pg_tx:query(H,
                    ["INSERT INTO loom.", Table, " (instance_id,", Parent, ",", Key,
                        ",payload) VALUES ($1,$2,$3,$4) ON CONFLICT (instance_id,", Parent, ",", Key,
                        ") DO UPDATE SET payload=EXCLUDED.payload"], [Instance, Id, K, B])
        end
    end, Entries),
    lists:foreach(fun(K) ->
        case maps:is_key(K, Wanted) of
            true -> ok;
            false -> {ok, 1} = loom_pg_tx:query(H,
                ["DELETE FROM loom.", Table, " WHERE instance_id=$1 AND ", Parent, "=$2 AND ", Key, "=$3"],
                [Instance, Id, K])
        end
    end, maps:keys(Existing)), ok.

hydrate(H, T = #task{execution_history = M}) when is_tuple(M) ->
    N = count(<<"history-v1">>, M),
    {loom_store_pg, #{instance := I}} = H,
    Entries = page(H, I, history, T#task.id, "payload", first),
    require(length(Entries) =:= N),
    require([K || {K, _} <- Entries] =:= lists:seq(1, N)),
    T#task{execution_history = [loom_pg_records:decode(B) || {_, B} <- Entries]};
hydrate(H, P = #project{planning_context = #{workflow := #{commands := M} = W} = C}) when is_tuple(M) ->
    N = count(<<"commands-v1">>, M),
    {loom_store_pg, #{instance := I}} = H,
    Entries = page(H, I, commands, P#project.id, "payload", first),
    require(length(Entries) =:= N),
    Commands = maps:from_list([{K, loom_pg_records:decode(B)} || {K, B} <- Entries]),
    P#project{planning_context = C#{workflow := W#{commands := Commands}}};
hydrate(H, E = #execution{result = M}) when is_tuple(M) ->
    N = count(<<"attempt-v1">>, M),
    {loom_store_pg, #{instance := I}} = H,
    Entries = page(H, I, attempt, E#execution.id, "payload", first),
    require(length(Entries) =:= N),
    Result = maps:from_list([{loom_pg_records:decode(K), loom_pg_records:decode(B)} || {K, B} <- Entries]),
    require(map_size(Result) =:= N),
    E#execution{result = Result};
hydrate(_, R) -> R.

count(Kind, {<<"loom.pg.collection">>, Kind, N}) when is_integer(N), N >= 0 -> N;
count(_, _) -> error({postgres, invalid_store_encoding}).
require(true) -> ok;
require(false) -> error({postgres, invalid_store_encoding}).

%% Page SQL transfers, not the materialized native collection. Complete native
%% history/receipt maps still consume memory proportional to retained evidence.
page(H, I, Kind, Id, Value, After) ->
    {Table, Parent, Key} = names(Kind),
    {Clause, Args} = case After of
        first -> {[], [I, Id]};
        K -> {[" AND ", Key, ">$3"], [I, Id, K]}
    end,
    {ok, _, Rows} = loom_pg_tx:query(H,
        ["SELECT ", Key, ",", Value, " FROM loom.", Table, " WHERE instance_id=$1 AND ", Parent,
            "=$2", Clause, " ORDER BY ", Key, " LIMIT 32"], Args),
    case length(Rows) < 32 of
        true -> Rows;
        false -> Rows ++ page(H, I, Kind, Id, Value, element(1, lists:last(Rows)))
    end.
names(history) -> {"task_history", "task_id", "ordinal"};
names(commands) -> {"workflow_commands", "workflow_id", "command_id"};
names(attempt) -> {"attempt_fields", "attempt_id", "field_key"}.
