%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Instance-wide local worker controls. Store commits precede queue dispatch;
%% immutable receipts never reapply an older limit on replay.
-module(loom_capacity_control).
-include_lib("loom_store/include/loom_store.hrl").
-export([call/4, initialize/1, query/3, change/4, result/3]).

call(Type, Instance, Context, Value) ->
    case loom_workflow:boundary(Type, Context, Value) of
        ok -> gen_server:call(loom_instance:service(Instance, loom_capacity_manager),
            {Type, Context, Value}, 10000);
        Error -> Error
    end.

initialize(Options) ->
    Store = loom_services:store(Options),
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, capacity_controls, local_workers) of
            {error, not_found} ->
                Setting = #{version => 1, revision => 0, max_workers => maps:get(max_workers, Options, 4)},
                ok = loom_store:put(Store, capacity_controls, #capacity_control{id = local_workers, data = Setting}),
                {ok, Setting};
            {ok, #capacity_control{data = Setting}} ->
                stored_differs(Options, Setting),
                valid_setting(Setting)
        end
    end).

%% A startup value seeds the setting once; later it changes only by command.
%% Say so when the host's configuration no longer matches what is stored.
stored_differs(Options, #{max_workers := Stored}) ->
    case maps:get(max_workers, Options, 4) of
        Stored -> ok;
        Configured -> logger:warning("loom: instance ~ts keeps its stored max_workers ~p; the configured ~p "
            "only seeds a new instance. Change it with a command.", [maps:get(instance_id, Options, <<"?">>), Stored, Configured])
    end;
stored_differs(_, _) -> ok.

valid_setting(#{version := 1, revision := R, max_workers := N} = Setting)
        when is_integer(R), R >= 0, R =< 9007199254740991, is_integer(N), N >= 0, N =< 1024 ->
    {ok, Setting};
valid_setting(_) -> loom_workflow:error_result(unsupported_capacity_version).

query(Options, Context, Setting) ->
    case authorize(Options, observe_capacity, Context, resource(Options)) of
        ok -> {ok, #{schema_version => 1, instance_id => maps:get(instance_id, Options),
            revision => maps:get(revision, Setting), max_workers => maps:get(max_workers, Setting),
            paused => maps:get(max_workers, Setting) =:= 0}};
        Error -> Error
    end.

change(Options, Context, Command, Current) ->
    case authorize(Options, manage_capacity, Context, (resource(Options))#{command => Command}) of
        ok ->
            Store = loom_services:store(Options),
            Key = key(Context, maps:get(command_id, Command)),
            {ok, Digest} = loom_protocol:digest(set_capacity, Command),
            Actor = actor(Context),
            loom_store:transaction(Store, fun() ->
                case loom_store:get(Store, capacity_controls, Key) of
                    {ok, #capacity_control{data = #{version := 1, actor_id := Actor,
                            digest := Digest, receipt := Receipt}}} -> {ok, Receipt, replay};
                    {ok, #capacity_control{data = #{version := 1, actor_id := Other}}} when Other =/= Actor ->
                        loom_workflow:error_result(forbidden);
                    {ok, #capacity_control{data = #{version := 1}}} -> loom_workflow:error_result(idempotency_conflict);
                    {ok, _} -> loom_workflow:error_result(unsupported_capacity_version);
                    {error, not_found} -> commit(Store, Options, Context, Command, Current, Key, Digest)
                end
            end);
        Error -> Error
    end.

commit(Store, Options, Context, Command, Current, Key, Digest) ->
    Revision = maps:get(revision, Current),
    case {maps:get(expected_revision, Command), Revision < 9007199254740991,
            loom_store:get(Store, capacity_controls, local_workers)} of
        {Revision, true, {ok, #capacity_control{data = Current}}} ->
            Next = Current#{revision => Revision + 1, max_workers => maps:get(max_workers, Command)},
            Receipt = #{schema_version => 1, command_id => maps:get(command_id, Command),
                instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Context),
                actor_id => actor(Context), expected_revision => Revision, revision => Revision + 1,
                previous_max_workers => maps:get(max_workers, Current),
                max_workers => maps:get(max_workers, Command), reason => maps:get(reason, Command),
                accepted_at_unix_ms => loom_clock:now_ms()},
            ok = loom_store:put(Store, capacity_controls, #capacity_control{id = local_workers, data = Next}),
            ok = loom_store:put(Store, capacity_controls, #capacity_control{id = Key, data = #{
                version => 1, actor_id => actor(Context), digest => Digest, receipt => Receipt}}),
            {ok, Receipt, Next};
        {Revision, false, _} -> loom_workflow:error_result(capacity_revision_exhausted);
        _ -> loom_workflow:error_result(stale_revision)
    end.

result(Options, Context, Query) ->
    case authorize(Options, observe_capacity, Context, resource(Options)) of
        ok ->
            Actor = actor(Context),
            case loom_store:get(loom_services:store(Options), capacity_controls, key(Context, maps:get(command_id, Query))) of
                {ok, #capacity_control{data = #{version := 1, actor_id := Actor, receipt := Receipt}}} -> {ok, Receipt};
                {ok, #capacity_control{data = #{actor_id := Actor}}} -> loom_workflow:error_result(unsupported_capacity_version);
                _ -> loom_workflow:error_result(not_found)
            end;
        Error -> Error
    end.

resource(Options) -> #{instance_id => maps:get(instance_id, Options)}.
actor(Context) -> maps:get(id, maps:get(actor, Context)).
key(Context, Id) -> {command, maps:get(scope, Context), Id}.
authorize(Options, Action, Context, Resource) -> loom_authorization:check(Options, Action, Context, Resource).
