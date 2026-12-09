%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Durable instance-wide operation admission ceiling. Admission reads the setting
%% under the same store transaction as its reservation; no coordinator caches it.
-module(loom_outstanding_control).
-include_lib("loom_store/include/loom_store.hrl").
-export([initialize/1, limit/1, query/2, change/3, result/3]).

initialize(Options) ->
    Store = loom_services:store(Options),
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, capacity_controls, outstanding_operations) of
            {error, not_found} ->
                Setting = #{version => 1, revision => 0,
                    max_outstanding => maps:get(max_outstanding, Options, infinity)},
                ok = loom_store:put(Store, capacity_controls,
                    #capacity_control{id = outstanding_operations, data = Setting}),
                {ok, Setting};
            {ok, #capacity_control{data = Setting}} ->
                stored_differs(Options, Setting),
                valid_setting(Setting)
        end
    end).

%% A startup value seeds the setting once; later it changes only by command.
%% Say so when the host's configuration no longer matches what is stored.
stored_differs(Options, #{max_outstanding := Stored}) ->
    case maps:get(max_outstanding, Options, infinity) of
        Stored -> ok;
        Configured -> logger:warning("loom: instance ~ts keeps its stored max_outstanding ~p; the configured ~p "
            "only seeds a new instance. Change it with a command.", [maps:get(instance_id, Options, <<"?">>), Stored, Configured])
    end;
stored_differs(_, _) -> ok.

valid_setting(#{version := 1, revision := R, max_outstanding := N} = Setting)
        when is_integer(R), R >= 0, R =< 9007199254740991,
             (N =:= infinity orelse (is_integer(N) andalso N >= 0 andalso N =< 1000000)) -> {ok, Setting};
valid_setting(_) -> loom_workflow:error_result(unsupported_capacity_version).

setting(Store) ->
    case loom_store:get(Store, capacity_controls, outstanding_operations) of
        {ok, #capacity_control{data = Setting}} -> valid_setting(Setting);
        _ -> loom_workflow:error_result(unsupported_capacity_version)
    end.

%% Internal admission/projection call. Embedded instances must have an initialized
%% setting; missing or unsupported records must never fall back to a larger boot limit.
limit(Options) ->
    case maps:is_key(instance_id, Options) of
        false -> maps:get(operation_limit, Options, infinity);
        true ->
            case setting(loom_services:store(Options)) of
                {ok, Setting} -> maps:get(max_outstanding, Setting);
                {error, Reason} -> error(Reason)
            end
    end.

query(Options, Context) ->
    case authorize(Options, observe_capacity, Context, resource(Options)) of
        ok ->
            case setting(loom_services:store(Options)) of
                {ok, S} -> {ok, #{schema_version => 1, instance_id => maps:get(instance_id, Options),
                    revision => maps:get(revision, S), max_outstanding => public_limit(maps:get(max_outstanding, S)),
                    admission_closed => maps:get(max_outstanding, S) =:= 0}};
                Error -> Error
            end;
        Error -> Error
    end.

change(Options, Context, Command) ->
    case authorize(Options, manage_outstanding_capacity, Context, (resource(Options))#{command => Command}) of
        ok ->
            Store = loom_services:store(Options), Key = key(Context, maps:get(command_id, Command)),
            {ok, Digest} = loom_protocol:digest(set_outstanding_capacity, Command), Actor = actor(Context),
            loom_store:authorized_transaction(Store, fun() -> setting(Store) end,
                fun
                    ({ok, _}) -> authorize(Options, manage_outstanding_capacity, Context,
                        (resource(Options))#{command => Command});
                    (Error) -> Error
                end,
                fun(_) ->
                    case loom_store:get(Store, capacity_controls, Key) of
                        {ok, #capacity_control{data = #{version := 1, actor_id := Actor,
                                digest := Digest, receipt := Receipt}}} -> {ok, Receipt};
                        {ok, #capacity_control{data = #{version := 1, actor_id := Other}}} when Other =/= Actor ->
                            loom_workflow:error_result(forbidden);
                        {ok, #capacity_control{data = #{version := 1}}} -> loom_workflow:error_result(idempotency_conflict);
                        {ok, _} -> loom_workflow:error_result(unsupported_capacity_version);
                        {error, not_found} -> commit(Store, Options, Context, Command, Key, Digest)
                    end
                end);
        Error -> Error
    end.

commit(Store, Options, Context, Command, Key, Digest) ->
    case setting(Store) of
        {ok, #{revision := Revision} = Current} ->
            case {maps:get(expected_revision, Command), Revision < 9007199254740991} of
                {Revision, true} ->
                    N = maps:get(max_outstanding, Command),
                    Next = Current#{revision => Revision + 1, max_outstanding => native_limit(N)},
                    Receipt = #{schema_version => 1, command_id => maps:get(command_id, Command),
                        instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Context),
                        actor_id => actor(Context), expected_revision => Revision, revision => Revision + 1,
                        previous_max_outstanding => public_limit(maps:get(max_outstanding, Current)),
                        max_outstanding => N, reason => maps:get(reason, Command),
                        accepted_at_unix_ms => loom_clock:now_ms()},
                    ok = loom_store:put(Store, capacity_controls,
                        #capacity_control{id = outstanding_operations, data = Next}),
                    ok = loom_store:put(Store, capacity_controls, #capacity_control{id = Key, data = #{
                        version => 1, actor_id => actor(Context), digest => Digest, receipt => Receipt}}),
                    {ok, Receipt};
                {Revision, false} -> loom_workflow:error_result(capacity_revision_exhausted);
                _ -> loom_workflow:error_result(stale_revision)
            end;
        Error -> Error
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

public_limit(infinity) -> null;
public_limit(N) -> N.
native_limit(null) -> infinity;
native_limit(N) -> N.
resource(Options) -> #{instance_id => maps:get(instance_id, Options)}.
actor(Context) -> maps:get(id, maps:get(actor, Context)).
key(Context, Id) -> {outstanding_command, maps:get(scope, Context), Id}.
authorize(Options, Action, Context, Resource) -> loom_authorization:check(Options, Action, Context, Resource).
