%% Event triggers. A trigger subscribes a workflow definition to one event type in
%% a scope, with an optional filter on the event payload. Publishing an event
%% starts one run for every enabled matching trigger. Each run's command identity
%% is derived from {event_id, trigger_id}, so publishing the same event again
%% returns the same runs instead of starting duplicates, and the same event ID
%% with a different payload is an idempotency conflict.
%%
%% Runs start as the trigger's owner under fresh submit authority, like scheduled
%% occurrences; the publisher needs only publish_event authority. Paused
%% definitions hold or reject the runs as for any submission.
-module(loom_event_trigger).
-include_lib("loom_store/include/loom_store.hrl").
-export([create/3, set/3, get/3, list/3, publish/3]).

-define(MAX_TRIGGERS, 128).
-define(MAX_MATCHES, 32).
-define(MAX, 9007199254740991).

create(Instance, Context, Command) ->
    with(create_event_trigger, Instance, Context, Command, fun(Options) ->
        Store = loom_services:store(Options), Scope = maps:get(scope, Context), Id = maps:get(trigger_id, Command),
        case authorize(Options, manage_event_triggers, Context, (resource(Options, Context, Id))#{command => Command}) of
            ok ->
                case loom_protocol:validate_definition(maps:get(definition, Command), maps:get(operations, Options)) of
                    {ok, _} ->
                        receipt(Store, Context, Command, create_event_trigger, fun() ->
                            case {loom_store:get(Store, capacity_controls, key(Scope, Id)), index(Store, Scope)} of
                                {{ok, _}, _} -> err(event_trigger_exists);
                                {_, Ids} when length(Ids) >= ?MAX_TRIGGERS -> err(event_trigger_limit_reached);
                                {_, Ids} ->
                                    Now = erlang:system_time(millisecond),
                                    T = #{version => 1, revision => 1, trigger_id => Id,
                                        event_type => maps:get(event_type, Command), definition => maps:get(definition, Command),
                                        input => maps:get(input, Command), filter => maps:get(filter, Command, []),
                                        enabled => maps:get(enabled, Command), context => Context,
                                        created_at_unix_ms => Now, reason => maps:get(reason, Command),
                                        batch => maps:get(batch, Command, null)},
                                    put(Store, key(Scope, Id), T),
                                    put(Store, {event_trigger_index, Scope}, #{version => 1, ids => lists:usort([Id | Ids])}),
                                    {ok, projection(Options, T)}
                            end
                        end);
                    Error -> Error
                end;
            Error -> Error
        end
    end).

set(Instance, Context, Command) ->
    with(set_event_trigger, Instance, Context, Command, fun(Options) ->
        Store = loom_services:store(Options), Scope = maps:get(scope, Context), Id = maps:get(trigger_id, Command),
        case authorize(Options, manage_event_triggers, Context, (resource(Options, Context, Id))#{command => Command}) of
            ok ->
                receipt(Store, Context, Command, set_event_trigger, fun() ->
                    case loom_store:get(Store, capacity_controls, key(Scope, Id)) of
                        {ok, #capacity_control{data = #{revision := R} = T}} when R < ?MAX ->
                            case maps:get(expected_revision, Command) =:= R of
                                true ->
                                    Next = T#{revision => R + 1, enabled => maps:get(enabled, Command),
                                        reason => maps:get(reason, Command)},
                                    put(Store, key(Scope, Id), Next),
                                    {ok, projection(Options, Next)};
                                false -> err(stale_revision)
                            end;
                        {ok, _} -> err(event_trigger_revision_exhausted);
                        _ -> err(not_found)
                    end
                end);
            Error -> Error
        end
    end).

get(Instance, Context, Query) ->
    with(event_trigger_query, Instance, Context, Query, fun(Options) ->
        Id = maps:get(trigger_id, Query),
        case authorize(Options, read_event_trigger, Context, resource(Options, Context, Id)) of
            ok ->
                case loom_store:get(loom_services:store(Options), capacity_controls, key(maps:get(scope, Context), Id)) of
                    {ok, #capacity_control{data = T}} -> {ok, projection(Options, T)};
                    _ -> err(not_found)
                end;
            Error -> Error
        end
    end).

list(Instance, Context, Query) ->
    with(event_trigger_list, Instance, Context, Query, fun(Options) ->
        Store = loom_services:store(Options), Scope = maps:get(scope, Context),
        case authorize(Options, list_event_triggers, Context, #{instance_id => maps:get(instance_id, Options), scope => Scope}) of
            ok ->
                Rows = [projection(Options, T) || Id <- index(Store, Scope),
                    {ok, #capacity_control{data = T}} <- [loom_store:get(Store, capacity_controls, key(Scope, Id))],
                    authorize(Options, read_event_trigger, Context, resource(Options, Context, Id)) =:= ok],
                {ok, #{schema_version => 1, instance_id => maps:get(instance_id, Options), scope => Scope,
                    event_triggers => Rows}};
            Error -> Error
        end
    end).

%% Start one run per enabled trigger whose type and filter match. Replies with
%% each matching trigger's run, or why it did not start, in trigger order.
publish(Instance, Context, Event) ->
    with(publish_event, Instance, Context, Event, fun(Options) ->
        Store = loom_services:store(Options), Scope = maps:get(scope, Context),
        Type = maps:get(type, Event), Payload = maps:get(payload, Event),
        case authorize(Options, publish_event, Context,
                #{instance_id => maps:get(instance_id, Options), scope => Scope, event => Event}) of
            ok ->
                %% Compare the type explicitly: a generator pattern would rebind it.
                Matching = [T || Id <- index(Store, Scope),
                    {ok, #capacity_control{data = T = #{enabled := true, event_type := TriggerType}}} <-
                        [loom_store:get(Store, capacity_controls, key(Scope, Id))],
                    TriggerType =:= Type, matches(maps:get(filter, T), Payload)],
                case length(Matching) =< ?MAX_MATCHES of
                    true ->
                        Registry = registry(Options),
                        Runs = [case maps:get(batch, T, null) of
                                    null -> start(Registry, Options, T, Event);
                                    _ -> loom_event_batch:add(Registry, Options, Scope, T, Event)
                                end || T <- Matching],
                        %% Running workflows waiting for this event, or cancelled by it.
                        #{resumed := Resumed, cancelled := Cancelled} =
                            loom_event_wait:dispatch(Instance, Options, Scope, Event),
                        {ok, #{schema_version => 1, event_id => maps:get(event_id, Event), type => Type, runs => Runs,
                            resumed => Resumed, cancelled => Cancelled}};
                    false -> err(event_match_limit_exceeded)
                end;
            Error -> Error
        end
    end).

start(Registry, Options, #{trigger_id := Id, context := Owner} = T, #{event_id := EventId, type := Type, payload := Payload}) ->
    CommandId = <<"evt-", (binary:encode_hex(crypto:hash(sha256, term_to_binary(
        {maps:get(instance_id, Options), maps:get(scope, Owner), EventId, Id}, [deterministic])), lowercase))/binary>>,
    Command = #{schema_version => 1, command_id => CommandId, host_run_id => CommandId,
        definition => maps:get(definition, T),
        input => #{<<"event">> => #{<<"id">> => EventId, <<"type">> => Type, <<"payload">> => Payload},
            <<"trigger_id">> => Id, <<"params">> => maps:get(input, T)}},
    case loom_control:submit_scheduled(Registry, Options, Owner, Command) of
        {ok, #{workflow_id := Run}} -> #{trigger_id => Id, status => accepted, workflow_id => Run};
        {error, #{code := Code}} -> #{trigger_id => Id, status => rejected, reason => Code, workflow_id => null}
    end.

matches(Filter, Payload) ->
    lists:all(fun(F) -> loom_condition:matches(F, Payload) end, Filter).

%% Idempotent command receipt for create/set, bound to actor and payload.
receipt(Store, Context, Command, Type, Apply) ->
    {ok, Digest} = loom_protocol:digest(Type, Command),
    Key = {event_trigger_command, maps:get(scope, Context), maps:get(command_id, Command)},
    Actor = maps:get(id, maps:get(actor, Context)),
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, capacity_controls, Key) of
            {ok, #capacity_control{data = #{actor_id := Actor, digest := Digest, reply := Reply}}} -> {ok, Reply};
            {ok, _} -> err(idempotency_conflict);
            {error, not_found} ->
                case Apply() of
                    {ok, Reply} ->
                        put(Store, Key, #{version => 1, actor_id => Actor, digest => Digest, reply => Reply}),
                        {ok, Reply};
                    Error -> Error
                end
        end
    end).

projection(Options, T) ->
    D = maps:get(definition, T), Owner = maps:get(context, T),
    (maps:with([trigger_id, event_type, filter, enabled, revision, reason, created_at_unix_ms], T))#{
        batch => maps:get(batch, T, null),
        schema_version => 1, instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Owner),
        name => maps:get(name, D), definition_version => maps:get(definition_version, D),
        owner_actor_id => maps:get(id, maps:get(actor, Owner))}.

with(Type, Instance, Context, Command, Fun) ->
    case loom_workflow:boundary(Type, Context, Command) of
        ok -> loom_api:command(fun() -> Fun(loom_instance:options(Instance)) end);
        Error -> Error
    end.

registry(Options) -> {loom_service, Registry, _} = maps:get(job_sup, Options), Registry.
index(Store, Scope) ->
    case loom_store:get(Store, capacity_controls, {event_trigger_index, Scope}) of
        {ok, #capacity_control{data = #{ids := Ids}}} -> Ids;
        _ -> []
    end.
key(Scope, Id) -> {event_trigger, Scope, Id}.
put(Store, Key, Data) -> ok = loom_store:put(Store, capacity_controls, #capacity_control{id = Key, data = Data}).
resource(Options, Context, Id) ->
    #{instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Context), trigger_id => Id}.
authorize(Options, Action, Context, Resource) -> loom_authorization:check(Options, Action, Context, Resource).
err(Code) -> loom_workflow:error_result(Code).
