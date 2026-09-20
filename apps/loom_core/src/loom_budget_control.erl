%% Durable cumulative microunit ceiling; disabled is explicit, never a reset.
%% Admission reads this setting in its reservation transaction, including when disabled.
-module(loom_budget_control).
-include_lib("loom_store/include/loom_store.hrl").
-export([initialize/1, limit/1, query/2, change/3, result/3]).

initialize(Options) ->
    Store = loom_services:store(Options),
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, capacity_controls, operation_budget) of
            {error, not_found} ->
                Setting = #{version => 1, revision => 0,
                    budget_microunits => maps:get(budget_microunits, Options, undefined)},
                ok = loom_store:put(Store, capacity_controls,
                    #capacity_control{id = operation_budget, data = Setting}),
                {ok, Setting};
            {ok, #capacity_control{data = Setting}} -> valid_setting(Setting)
        end
    end).

valid_setting(#{version := 1, revision := R, budget_microunits := N} = Setting)
        when is_integer(R), R >= 0, R =< 9007199254740991,
             (N =:= undefined orelse (is_integer(N) andalso N >= 0 andalso N =< 9007199254740991)) -> {ok, Setting};
valid_setting(_) -> loom_workflow:error_result(unsupported_budget_version).

setting(Store) ->
    case loom_store:get(Store, capacity_controls, operation_budget) of
        {ok, #capacity_control{data = Setting}} -> valid_setting(Setting);
        _ -> loom_workflow:error_result(unsupported_budget_version)
    end.

%% Internal admission/projection call. Embedded instances must have an initialized
%% setting; missing or unsupported records must never fall back to a larger boot limit.
limit(Options) ->
    case maps:is_key(instance_id, Options) of
        false -> maps:get(budget_microunits, Options, undefined);
        true ->
            case setting(loom_services:store(Options)) of
                {ok, Setting} -> maps:get(budget_microunits, Setting);
                {error, Reason} -> error(Reason)
            end
    end.

query(Options, Context) ->
    case authorize(Options, observe_budget, Context, resource(Options)) of
        ok ->
            case setting(loom_services:store(Options)) of
                {ok, S} -> {ok, #{schema_version => 1, instance_id => maps:get(instance_id, Options),
                    revision => maps:get(revision, S), budget_microunits => public_limit(maps:get(budget_microunits, S)),
                    enabled => maps:get(budget_microunits, S) =/= undefined}};
                Error -> Error
            end;
        Error -> Error
    end.

change(Options, Context, Command) ->
    case authorize(Options, manage_budget, Context, (resource(Options))#{command => Command}) of
        ok ->
            Store = loom_services:store(Options), Key = key(Context, maps:get(command_id, Command)),
            {ok, Digest} = loom_protocol:digest(set_budget, Command), Actor = actor(Context),
            loom_store:transaction(Store, fun() ->
                %% Lock the setting before the final policy check: a command may
                %% have waited behind an admission transaction after its first check.
                case setting(Store) of
                    {ok, _} -> case authorize(Options, manage_budget, Context,
                            (resource(Options))#{command => Command}) of
                        ok -> case loom_store:get(Store, capacity_controls, Key) of
                            {ok, #capacity_control{data = #{version := 1, actor_id := Actor,
                                    digest := Digest, receipt := Receipt}}} -> {ok, Receipt};
                            {ok, #capacity_control{data = #{version := 1, actor_id := Other}}} when Other =/= Actor ->
                                loom_workflow:error_result(forbidden);
                            {ok, #capacity_control{data = #{version := 1}}} -> loom_workflow:error_result(idempotency_conflict);
                            {ok, _} -> loom_workflow:error_result(unsupported_budget_version);
                            {error, not_found} -> commit(Store, Options, Context, Command, Key, Digest)
                        end;
                        Error -> Error
                    end;
                    Error -> Error
                end
            end);
        Error -> Error
    end.

commit(Store, Options, Context, Command, Key, Digest) ->
    case setting(Store) of
        {ok, #{revision := Revision} = Current} ->
            case {maps:get(expected_revision, Command), Revision < 9007199254740991} of
                {Revision, true} ->
                    N = maps:get(budget_microunits, Command),
                    Next = Current#{revision => Revision + 1, budget_microunits => native_limit(N)},
                    Receipt = #{schema_version => 1, command_id => maps:get(command_id, Command),
                        instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Context),
                        actor_id => actor(Context), expected_revision => Revision, revision => Revision + 1,
                        previous_budget_microunits => public_limit(maps:get(budget_microunits, Current)),
                        budget_microunits => N, reason => maps:get(reason, Command),
                        accepted_at_unix_ms => erlang:system_time(millisecond)},
                    ok = loom_store:put(Store, capacity_controls,
                        #capacity_control{id = operation_budget, data = Next}),
                    ok = loom_store:put(Store, capacity_controls, #capacity_control{id = Key, data = #{
                        version => 1, actor_id => actor(Context), digest => Digest, receipt => Receipt}}),
                    {ok, Receipt};
                {Revision, false} -> loom_workflow:error_result(budget_revision_exhausted);
                _ -> loom_workflow:error_result(stale_revision)
            end;
        Error -> Error
    end.

result(Options, Context, Query) ->
    case authorize(Options, observe_budget, Context, resource(Options)) of
        ok ->
            Actor = actor(Context),
            case loom_store:get(loom_services:store(Options), capacity_controls, key(Context, maps:get(command_id, Query))) of
                {ok, #capacity_control{data = #{version := 1, actor_id := Actor, receipt := Receipt}}} -> {ok, Receipt};
                {ok, #capacity_control{data = #{actor_id := Actor}}} -> loom_workflow:error_result(unsupported_budget_version);
                _ -> loom_workflow:error_result(not_found)
            end;
        Error -> Error
    end.

public_limit(undefined) -> null;
public_limit(N) -> N.
native_limit(null) -> undefined;
native_limit(N) -> N.
resource(Options) -> #{instance_id => maps:get(instance_id, Options)}.
actor(Context) -> maps:get(id, maps:get(actor, Context)).
key(Context, Id) -> {budget_command, maps:get(scope, Context), Id}.
authorize(Options, Action, Context, Resource) -> loom_authorization:check(Options, Action, Context, Resource).
