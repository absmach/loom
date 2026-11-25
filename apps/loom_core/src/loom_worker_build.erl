%% Worker versioning. Remote workers report a `build_id` with discovery and claims.
%% An operator names the scope's current build; a run submitted while one is set
%% is pinned to it (workflow `worker_build`), and every remote attempt of a pinned
%% run is claimable only by workers of that build, so a deployment never moves a
%% running or paused run onto new code. Children inherit their parent's pin.
%%
%% A run with no pin (submitted while no build was current, or of a definition with
%% `versioning: auto_upgrade`) follows the current build: each of its attempts is
%% claimable by workers of the build current when a worker asks. With no current
%% build set, any worker claims any attempt, as before versioning.
%%
%% Continue-as-new, replay, schedules and triggers submit new runs, so they take
%% the current build. An old build has drained when listing runs with its
%% `worker_build` returns no active ones.
-module(loom_worker_build).
-include_lib("loom_store/include/loom_store.hrl").
-export([set/3, get/3, result/3, current/2, pin/2, required/2]).

-define(MAX, 9007199254740991).

set(Instance, Context, Command) ->
    case loom_workflow:boundary(set_worker_build, Context, Command) of
        ok -> loom_api:command(fun() -> change(loom_instance:options(Instance), Context, Command) end);
        Error -> Error
    end.

get(Instance, Context, Query) ->
    case loom_workflow:boundary(worker_build_query, Context, Query) of
        ok ->
            loom_api:call(fun() ->
                Options = loom_instance:options(Instance),
                case loom_authorization:check(Options, observe_worker_build, Context, resource(Options, Context)) of
                    ok -> {ok, projection(Options, Context, setting(loom_services:store(Options), maps:get(scope, Context)))};
                    Error -> Error
                end
            end);
        Error -> Error
    end.

%% The creating actor's receipt for one change; never reapplies it.
result(Instance, Context, Query) ->
    case loom_workflow:boundary(worker_build_result, Context, Query) of
        ok ->
            loom_api:call(fun() ->
                Options = loom_instance:options(Instance),
                case loom_authorization:check(Options, observe_worker_build, Context, resource(Options, Context)) of
                    ok ->
                        Key = {worker_build_command, maps:get(scope, Context), maps:get(command_id, Query)},
                        Actor = actor(Context),
                        case loom_store:get(loom_services:store(Options), capacity_controls, Key) of
                            {ok, #capacity_control{data = #{actor_id := Actor, receipt := Receipt}}} -> {ok, Receipt};
                            _ -> loom_workflow:error_result(not_found)
                        end;
                    Error -> Error
                end
            end);
        Error -> Error
    end.

%% The scope's current build, or null.
current(Options, Scope) -> maps:get(current, setting(loom_services:store(Options), Scope)).

%% Workflow metadata pinning a run being built (pure): submission resolves the
%% build into `Options` (the parent's for a child, else the current one).
pin(Options, Definition) ->
    case {maps:get(versioning, Definition, pinned), maps:get(worker_build, Options, null)} of
        {pinned, Build} when is_binary(Build) -> #{worker_build => Build};
        _ -> #{}
    end.

%% The build a worker needs to claim this queued remote attempt (`none`: any).
%% `Current` is the scope's current build, read once per discovery or claim.
required(#execution{result = R}, Current) ->
    case maps:get(worker_build, R, null) of
        null when Current =:= null -> none;
        null -> Current;
        Build -> Build
    end.

change(Options, Context, Command) ->
    case loom_authorization:check(Options, manage_worker_build, Context, (resource(Options, Context))#{command => Command}) of
        ok ->
            Store = loom_services:store(Options),
            Key = {worker_build_command, maps:get(scope, Context), maps:get(command_id, Command)},
            {ok, Digest} = loom_protocol:digest(set_worker_build, Command), Actor = actor(Context),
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
    Scope = maps:get(scope, Context),
    #{revision := Revision, current := Previous} = Current = setting(Store, Scope),
    case {maps:get(expected_revision, Command), Revision < ?MAX} of
        {Revision, true} ->
            Now = erlang:system_time(millisecond),
            Next = Current#{revision => Revision + 1, current => maps:get(current, Command),
                reason => maps:get(reason, Command), actor_id => actor(Context), changed_at_unix_ms => Now},
            Receipt = #{schema_version => 1, command_id => maps:get(command_id, Command),
                instance_id => maps:get(instance_id, Options), scope => Scope, actor_id => actor(Context),
                expected_revision => Revision, revision => Revision + 1, previous => Previous,
                current => maps:get(current, Command), reason => maps:get(reason, Command), accepted_at_unix_ms => Now},
            ok = loom_store:put(Store, capacity_controls, #capacity_control{id = {worker_build, Scope}, data = Next}),
            ok = loom_store:put(Store, capacity_controls, #capacity_control{id = Key,
                data = #{version => 1, actor_id => actor(Context), digest => Digest, receipt => Receipt}}),
            {ok, Receipt};
        {Revision, false} -> loom_workflow:error_result(worker_build_revision_exhausted);
        _ -> loom_workflow:error_result(stale_revision)
    end.

setting(Store, Scope) ->
    Base = #{version => 1, revision => 0, current => null, reason => null, actor_id => null, changed_at_unix_ms => null},
    case loom_store:get(Store, capacity_controls, {worker_build, Scope}) of
        {ok, #capacity_control{data = #{version := 1} = S}} -> maps:merge(Base, S);
        _ -> Base
    end.

projection(Options, Context, S) ->
    (maps:with([revision, current, reason, actor_id, changed_at_unix_ms], S))#{schema_version => 1,
        instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Context)}.

resource(Options, Context) -> #{instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Context)}.
actor(Context) -> maps:get(id, maps:get(actor, Context)).
