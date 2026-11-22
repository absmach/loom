%% Durable pause of one workflow definition name within a scope. While paused,
%% new top-level submissions and scheduled occurrences of that name are rejected
%% with `definition_paused`; runs already admitted, and children of running
%% parents, continue. Commands are revision-checked with immutable receipts.
-module(loom_definition_pause).
-include_lib("loom_store/include/loom_store.hrl").
-export([set/3, get/3, paused/3]).

-define(MAX, 9007199254740991).

set(Instance, Context, Command) ->
    case loom_workflow:boundary(set_definition_pause, Context, Command) of
        ok -> loom_api:command(fun() -> change(loom_instance:options(Instance), Context, Command) end);
        Error -> Error
    end.

get(Instance, Context, Query) ->
    case loom_workflow:boundary(definition_pause_query, Context, Query) of
        ok ->
            loom_api:call(fun() ->
                Options = loom_instance:options(Instance), Name = maps:get(name, Query),
                case authorize(Options, observe_definition_pause, Context, resource(Options, Context, Name)) of
                    ok -> {ok, projection(Options, Context, Name, setting(loom_services:store(Options), Context, Name))};
                    Error -> Error
                end
            end);
        Error -> Error
    end.

%% Admission check. Read on every top-level submission; absent means running.
paused(Options, Context, Name) ->
    maps:get(paused, setting(loom_services:store(Options), Context, Name)).

change(Options, Context, Command) ->
    Name = maps:get(name, Command), Resource = (resource(Options, Context, Name))#{command => Command},
    case authorize(Options, manage_definition_pause, Context, Resource) of
        ok ->
            Store = loom_services:store(Options),
            Key = {definition_pause_command, maps:get(scope, Context), maps:get(command_id, Command)},
            {ok, Digest} = loom_protocol:digest(set_definition_pause, Command), Actor = actor(Context),
            loom_store:transaction(Store, fun() ->
                case loom_store:get(Store, capacity_controls, Key) of
                    {ok, #capacity_control{data = #{version := 1, actor_id := Actor, digest := Digest, receipt := Receipt}}} ->
                        {ok, Receipt};
                    {ok, #capacity_control{data = #{version := 1, actor_id := Other}}} when Other =/= Actor ->
                        loom_workflow:error_result(forbidden);
                    {ok, _} -> loom_workflow:error_result(idempotency_conflict);
                    {error, not_found} -> commit(Store, Options, Context, Command, Key, Digest)
                end
            end);
        Error -> Error
    end.

commit(Store, Options, Context, Command, Key, Digest) ->
    Name = maps:get(name, Command),
    #{revision := Revision} = Current = setting(Store, Context, Name),
    case {maps:get(expected_revision, Command), Revision < ?MAX} of
        {Revision, true} ->
            Now = erlang:system_time(millisecond),
            Next = #{version => 1, revision => Revision + 1, paused => maps:get(paused, Command),
                reason => maps:get(reason, Command), actor_id => actor(Context), changed_at_unix_ms => Now},
            Receipt = #{schema_version => 1, command_id => maps:get(command_id, Command),
                instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Context), name => Name,
                actor_id => actor(Context), expected_revision => Revision, revision => Revision + 1,
                previous_paused => maps:get(paused, Current), paused => maps:get(paused, Command),
                reason => maps:get(reason, Command), accepted_at_unix_ms => Now},
            ok = loom_store:put(Store, capacity_controls,
                #capacity_control{id = setting_key(Context, Name), data = Next}),
            ok = loom_store:put(Store, capacity_controls, #capacity_control{id = Key,
                data = #{version => 1, actor_id => actor(Context), digest => Digest, receipt => Receipt}}),
            {ok, Receipt};
        {Revision, false} -> loom_workflow:error_result(definition_pause_revision_exhausted);
        _ -> loom_workflow:error_result(stale_revision)
    end.

setting(Store, Context, Name) ->
    case loom_store:get(Store, capacity_controls, setting_key(Context, Name)) of
        {ok, #capacity_control{data = #{version := 1} = S}} -> S;
        _ -> #{version => 1, revision => 0, paused => false, reason => null, actor_id => null,
            changed_at_unix_ms => null}
    end.

projection(Options, Context, Name, S) ->
    (maps:with([revision, paused, reason, actor_id, changed_at_unix_ms], S))#{schema_version => 1,
        instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Context), name => Name}.

setting_key(Context, Name) -> {definition_pause, maps:get(scope, Context), Name}.
resource(Options, Context, Name) ->
    #{instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Context), name => Name}.
actor(Context) -> maps:get(id, maps:get(actor, Context)).
authorize(Options, Action, Context, Resource) -> loom_authorization:check(Options, Action, Context, Resource).
