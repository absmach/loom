%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Durable pause of one workflow definition name within a scope.
%%
%% `mode: hold` (default): new top-level submissions and scheduled occurrences
%% are stored as `held` runs in a bounded FIFO backlog (`max_held`, default
%% 1,000) and start nothing. On resume the instance owner releases them in
%% arrival order at `release_per_second` (default 10) through normal admission,
%% so a backlog cannot stampede capacity. While a backlog drains, new
%% submissions join its tail to keep order. Each released run's deadline starts
%% at release. With `max_hold_ms`, runs held longer are cancelled with
%% `hold_expired` instead of running on stale input. Held runs can be cancelled.
%%
%% `mode: reject`: new submissions return `definition_paused`.
%%
%% In both modes admitted runs, and children of running parents, continue.
-module(loom_definition_pause).
-include_lib("loom_store/include/loom_store.hrl").
-export([set/3, get/3, admission/3, hold/4, release_due/2, cancel_held/3]).

-define(MAX, 9007199254740991).
-define(INDEX, definition_hold_index).
-define(DEFAULTS, #{mode => hold, max_held => 1000, max_hold_ms => null, release_per_second => 10}).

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
                    ok -> {ok, projection(Options, Context, Name,
                        setting(loom_services:store(Options), maps:get(scope, Context), Name))};
                    Error -> Error
                end
            end);
        Error -> Error
    end.

%% Admission decision for a top-level submission: run, hold or reject.
admission(Options, Context, Name) ->
    S = setting(loom_services:store(Options), maps:get(scope, Context), Name),
    case {maps:get(paused, S), maps:get(mode, S), maps:get(held, S)} of
        {true, reject, _} -> reject;
        {true, hold, _} -> hold;
        {false, _, [_ | _]} -> hold;
        _ -> run
    end.

%% Store the built project as a held run and append it to the backlog in one
%% transaction. Returns `run` if the pause ended meanwhile.
hold(Options, Context, Name, Project) ->
    Store = loom_services:store(Options), Scope = maps:get(scope, Context),
    loom_store:transaction(Store, fun() ->
        S = setting(Store, Scope, Name),
        Held = maps:get(held, S),
        case admission(Options, Context, Name) of
            run -> run;
            reject -> loom_workflow:error_result(definition_paused);
            hold when length(Held) >= map_get(max_held, S) -> loom_workflow:error_result(definition_hold_full);
            hold ->
                Now = loom_clock:now_ms(),
                W = loom_workflow:metadata(Project),
                HeldProject = Project#project{status = held, planning_context = #{workflow =>
                    W#{hold => #{status => held, definition => Name, held_at_unix_ms => Now}}}},
                _ = loom_workflow:save(HeldProject, #{}, Options, workflow_submitted, #{<<"held">> => true}),
                put_setting(Store, Scope, Name, S#{held => Held ++ [#{workflow_id => Project#project.id, held_at_unix_ms => Now}]}),
                {ok, #{schema_version => 1, workflow_id => Project#project.id}}
        end
    end).

%% Called once a second by the instance owner. Expires stale entries, then
%% releases up to release_per_second runs per unpaused definition.
release_due(Registry, Options) ->
    Store = loom_services:store(Options),
    lists:foreach(fun({Scope, Name}) ->
        expire(Store, Options, Scope, Name),
        S = setting(Store, Scope, Name),
        case maps:get(paused, S) of
            true -> ok;
            false ->
                Batch = lists:sublist(maps:get(held, S), maps:get(release_per_second, S)),
                lists:foreach(fun(#{workflow_id := Id}) -> release(Registry, Store, Options, Scope, Name, Id) end, Batch)
        end
    end, index(Store)).

expire(Store, Options, Scope, Name) ->
    S = setting(Store, Scope, Name), Now = loom_clock:now_ms(),
    case maps:get(max_hold_ms, S) of
        null -> ok;
        Limit ->
            [finish_held(Store, Options, Scope, Name, Id, cancelled, workflow_hold_expired,
                #{<<"reason">> => <<"hold_expired">>}) || #{workflow_id := Id, held_at_unix_ms := At} <- maps:get(held, S),
                Now - At > Limit],
            ok
    end,
    %% A run's own ttl_ms, counted from its submission.
    [loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, projects, Id) of
            {ok, P = #project{status = held}} -> loom_flow:expire_held(Options, P, Now);
            _ -> ok
        end,
        dequeue(Store, Scope, Name, Id)
    end) || #{workflow_id := Id} <- maps:get(held, setting(Store, Scope, Name)), expired(Store, Id, Now)],
    ok.

expired(Store, Id, Now) ->
    case loom_store:get(Store, projects, Id) of
        {ok, P = #project{status = held}} ->
            case loom_workflow:expires_at(P) of null -> false; At -> At =< Now end;
        _ -> false
    end.

release(Registry, Store, Options, Scope, Name, Id) ->
    Released = loom_store:transaction(Store, fun() ->
        S = setting(Store, Scope, Name),
        case {lists:any(fun(#{workflow_id := H}) -> H =:= Id end, maps:get(held, S)), loom_store:get(Store, projects, Id)} of
            {true, {ok, P = #project{status = held}}} when not map_get(paused, S) ->
                %% Flow-controlled runs move to their key's queue instead of starting.
                case loom_flow:adopt(Options, P) of
                    adopted -> dequeue(Store, Scope, Name, Id), adopted;
                    no_flow -> activate(Store, Options, Scope, Name, Id, P)
                end;
            {true, _} -> dequeue(Store, Scope, Name, Id), skip;
            _ -> skip
        end
    end),
    case Released of
        {ok, Project} ->
            Manager = loom_services:resolve({loom_service, Registry, loom_project_sup_sup}),
            _ = loom_project_sup_sup:start_project(Manager, Project, [], Options), ok;
        adopted -> loom_flow:kick(Options);
        skip -> ok
    end.

activate(Store, Options, Scope, Name, Id, P) ->
    W = loom_workflow:metadata(P), Now = loom_clock:now_ms(),
    Limit = maps:get(max_duration_ms, maps:get(limits, maps:get(definition, W))),
    Next = P#project{status = active, planning_context = #{workflow => W#{deadline => Now + Limit,
        hold => (maps:get(hold, W))#{status => released, released_at_unix_ms => Now, started => false}}}},
    Saved = loom_workflow:save(Next, maps:get(statuses, W), Options, workflow_released, #{}),
    dequeue(Store, Scope, Name, Id),
    {ok, Saved}.

%% Cancel command on a held run: no coordinator exists, nothing has started.
cancel_held(Prepared, Options, Audit) ->
    Store = loom_services:store(Options), W = loom_workflow:metadata(Prepared),
    #{definition := Name} = maps:get(hold, W), Scope = maps:get(scope, maps:get(context, W)),
    loom_store:transaction(Store, fun() ->
        Saved = loom_workflow:save(Prepared#project{status = cancelled}, maps:get(statuses, W), Options,
            workflow_cancelled, Audit),
        dequeue(Store, Scope, Name, Prepared#project.id),
        {ok, Saved}
    end).

finish_held(Store, Options, Scope, Name, Id, Status, Event, Data) ->
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, projects, Id) of
            {ok, P = #project{status = held}} ->
                W = loom_workflow:metadata(P),
                _ = loom_workflow:save(P#project{status = Status}, maps:get(statuses, W), Options, Event, Data);
            _ -> ok
        end,
        dequeue(Store, Scope, Name, Id)
    end).

dequeue(Store, Scope, Name, Id) ->
    S = setting(Store, Scope, Name),
    put_setting(Store, Scope, Name, S#{held => [E || E = #{workflow_id := H} <- maps:get(held, S), H =/= Id]}).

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
    Name = maps:get(name, Command), Scope = maps:get(scope, Context),
    #{revision := Revision} = Current = setting(Store, Scope, Name),
    case {maps:get(expected_revision, Command), Revision < ?MAX} of
        {Revision, true} ->
            Now = loom_clock:now_ms(),
            Policy = maps:with([mode, max_held, max_hold_ms, release_per_second], Command),
            Next = maps:merge(Current, Policy#{revision => Revision + 1, paused => maps:get(paused, Command),
                reason => maps:get(reason, Command), actor_id => actor(Context), changed_at_unix_ms => Now}),
            Receipt = (maps:with([mode, max_held, max_hold_ms, release_per_second], Next))#{schema_version => 1,
                command_id => maps:get(command_id, Command), instance_id => maps:get(instance_id, Options),
                scope => Scope, name => Name, actor_id => actor(Context), expected_revision => Revision,
                revision => Revision + 1, previous_paused => maps:get(paused, Current), paused => maps:get(paused, Command),
                held_count => length(maps:get(held, Next)), reason => maps:get(reason, Command), accepted_at_unix_ms => Now},
            put_setting(Store, Scope, Name, Next),
            ok = loom_store:put(Store, capacity_controls, #capacity_control{id = Key,
                data = #{version => 1, actor_id => actor(Context), digest => Digest, receipt => Receipt}}),
            {ok, Receipt};
        {Revision, false} -> loom_workflow:error_result(definition_pause_revision_exhausted);
        _ -> loom_workflow:error_result(stale_revision)
    end.

setting(Store, Scope, Name) ->
    Base = maps:merge(?DEFAULTS, #{version => 1, revision => 0, paused => false, reason => null,
        actor_id => null, changed_at_unix_ms => null, held => []}),
    case loom_store:get(Store, capacity_controls, {definition_pause, Scope, Name}) of
        {ok, #capacity_control{data = #{version := 1} = S}} -> maps:merge(Base, S);
        _ -> Base
    end.

%% The index names only definitions whose backlog is non-empty, so the
%% once-a-second owner reads one record instead of every control row.
put_setting(Store, Scope, Name, S) ->
    ok = loom_store:put(Store, capacity_controls, #capacity_control{id = {definition_pause, Scope, Name}, data = S}),
    Keys = index(Store), Entry = {Scope, Name},
    Next = case maps:get(held, S) of
        [] -> lists:delete(Entry, Keys);
        _ -> lists:usort([Entry | Keys])
    end,
    case Next =:= Keys of
        true -> ok;
        false -> ok = loom_store:put(Store, capacity_controls, #capacity_control{id = ?INDEX, data = #{version => 1, keys => Next}})
    end.

index(Store) ->
    case loom_store:get(Store, capacity_controls, ?INDEX) of
        {ok, #capacity_control{data = #{version := 1, keys := Keys}}} -> Keys;
        _ -> []
    end.

projection(Options, Context, Name, S) ->
    Held = maps:get(held, S),
    (maps:with([revision, paused, reason, actor_id, changed_at_unix_ms, mode, max_held, max_hold_ms,
        release_per_second], S))#{schema_version => 1, instance_id => maps:get(instance_id, Options),
        scope => maps:get(scope, Context), name => Name, held_count => length(Held),
        oldest_held_at_unix_ms => case Held of [] -> null; [#{held_at_unix_ms := At} | _] -> At end}.

resource(Options, Context, Name) ->
    #{instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Context), name => Name}.
actor(Context) -> maps:get(id, maps:get(actor, Context)).
authorize(Options, Action, Context, Resource) -> loom_authorization:check(Options, Action, Context, Resource).
