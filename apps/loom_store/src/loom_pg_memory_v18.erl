%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Schema 18 moves durable memory (loom_memory) out of capacity_controls into
%% memory_entries, so memory written before the upgrade keeps its values and
%% revisions:
%%
%%   {memory, Scope, Store, Key}   -> memory_entries {Scope, Store, Key}, no expiry
%%   {memory_seq, Scope, Store}    -> memory_entries {Scope, Store, <<>>} (the
%%                                    store's revision counter and key count)
%%
%% Runs inside the migration transaction. Other capacity controls are never
%% changed. Keys and payloads are decoded with loom_pg_codec, which only reads
%% atoms that already exist: the atoms such records use are named here, so they
%% exist when this module is loaded, and a key with any other atom is not memory.
-module(loom_pg_memory_v18).
-include("loom_store.hrl").
-export([migrate/1, convert/2]).

%% Every atom a memory record of schema 17 can hold.
-define(ATOMS, [memory, memory_seq, memory_entry, capacity_control, application, tenant, resource,
    version, value, revision, updated_at_unix_ms, updated_by, actor_id, workflow_id, step_id,
    expires_at_unix_ms, next, keys, null, true, false]).

migrate(P) ->
    _ = ?ATOMS,
    pages(P, first).

pages(P, After) ->
    {Clause, Args} = case After of
        first -> {"", []};
        {I, K} -> {" WHERE (instance_id,control_key)>($1,$2)", [I, K]}
    end,
    {ok, _, Rows} = loom_pg_connection:query(P,
        ["SELECT instance_id,control_key,payload FROM loom.capacity_controls", Clause,
         " ORDER BY instance_id,control_key LIMIT 64"], Args),
    lists:foreach(fun({Instance, Key, Payload}) ->
        case convert(Key, Payload) of
            {ok, Entry} ->
                {Scope, Store, MemoryKey} = Entry#memory_entry.id,
                Expires = case maps:get(expires_at_unix_ms, Entry#memory_entry.data, null) of
                    X when is_integer(X) -> X;
                    _ -> null
                end,
                {ok, _} = loom_pg_connection:query(P,
                    "INSERT INTO loom.memory_entries(instance_id,scope,store,memory_key,expires_at_ms,payload) "
                    "VALUES ($1,$2,$3,$4,$5,$6) ON CONFLICT DO NOTHING",
                    [Instance, loom_pg_records:encode(Scope), Store, MemoryKey, Expires, loom_pg_records:encode(Entry)]),
                {ok, 1} = loom_pg_connection:query(P,
                    "DELETE FROM loom.capacity_controls WHERE instance_id=$1 AND control_key=$2", [Instance, Key]);
            skip -> ok
        end
    end, Rows),
    case Rows of
        [] -> ok;
        _ -> {LastI, LastK, _} = lists:last(Rows), pages(P, {LastI, LastK})
    end.

%% The memory_entries record for a capacity control that holds memory, or skip.
convert(KeyBytes, Payload) ->
    case loom_pg_codec:decode(KeyBytes) of
        {ok, {memory, Scope, Store, Key}} when is_binary(Store), is_binary(Key) ->
            entry({Scope, Store, Key}, Payload);
        {ok, {memory_seq, Scope, Store}} when is_binary(Store) ->
            entry({Scope, Store, <<>>}, Payload);
        _ -> skip
    end.

entry(Id, Payload) ->
    case loom_pg_codec:decode(Payload) of
        {ok, #capacity_control{data = #{version := 1} = Data}} ->
            Full = case element(3, Id) of
                <<>> -> Data;
                _ -> maps:merge(#{expires_at_unix_ms => null}, Data)
            end,
            {ok, #memory_entry{id = Id, data = Full}};
        _ -> error({memory_v18, undecodable})
    end.
