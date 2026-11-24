%% Event correlation for running workflows. A journaled step can wait in code for
%% the next published event of a type whose payload matches a filter, and a
%% definition's `cancel_on` cancels a run when an event matching values from its
%% input is published. Watches are indexed per scope and event type; publishing
%% an event delivers it to every matching watch. Only events published after a
%% watch was recorded count.
-module(loom_event_wait).
-include_lib("loom_store/include/loom_store.hrl").
-export([watch_wait/5, watch_cancel/2, dispatch/4, signal_name/1]).

-define(MAX_WATCHES, 1000).

%% The signal name a journaled event wait records and is resumed with.
signal_name(Type) -> <<"event:", Type/binary>>.

%% Record a journaled step waiting for an event (inside the begin transaction).
watch_wait(Store, Envelope, Key, Type, Filter) ->
    #{workflow_id := W, task_id := T, scope := Scope} = Envelope,
    {ok, #task{title = Step}} = loom_store:get(Store, tasks, T),
    put_watch(Store, Scope, Type, {wait, W, T, Key},
        #{kind => wait, workflow_id => W, task_id => T, step_id => Step, filter => Filter}).

%% Record a new run's `cancel_on` watches (inside its submission transaction).
%% Each compares event payload paths with values taken from the run input.
watch_cancel(Store, #project{id = Id} = P) ->
    W = loom_workflow:metadata(P),
    Input = maps:get(input, maps:get(submission, W), #{}),
    Scope = maps:get(scope, maps:get(context, W)),
    lists:foreach(fun({N, #{event_type := Type} = C}) ->
        Match = [{Event, loom_condition:lookup(In, Input)} || #{event := Event, input := In} <- maps:get(match, C, [])],
        put_watch(Store, Scope, Type, {cancel, Id, N}, #{kind => cancel, workflow_id => Id, match => Match})
    end, lists:enumerate(maps:get(cancel_on, maps:get(definition, W), []))).

%% Deliver a published event to every matching watch in its scope. Returns the
%% runs resumed and cancelled. A watch is removed once delivered, or when its run
%% no longer waits for it.
dispatch(Instance, Options, Scope, #{event_id := EventId, type := Type, payload := Payload}) ->
    Store = loom_services:store(Options),
    Watches = maps:to_list(watches(Store, Scope, Type)),
    Event = #{<<"id">> => EventId, <<"type">> => Type, <<"payload">> => Payload},
    Results = [{Id, deliver(Instance, Store, Watch, EventId, Type, Event)}
        || {Id, Watch} <- Watches, matches(Watch, Payload)],
    lists:foreach(fun({Id, Result}) -> Result =:= retry orelse remove(Store, Scope, Type, Id) end, Results),
    #{resumed => [maps:get(workflow_id, W) || {Id, resumed} <- Results, {ok, W} <- [maps:find(Id, maps:from_list(Watches))]],
      cancelled => [maps:get(workflow_id, W) || {Id, cancelled} <- Results, {ok, W} <- [maps:find(Id, maps:from_list(Watches))]]}.

matches(#{kind := wait, filter := Filter}, Payload) ->
    lists:all(fun(F) -> loom_condition:matches(F, Payload) end, Filter);
matches(#{kind := cancel, match := Match}, Payload) ->
    lists:all(fun({Path, Value}) -> Value =/= missing andalso loom_condition:lookup(Path, Payload) =:= Value end, Match).

%% Act as the run's own context, with a command ID derived from the event, so a
%% republished event or a lost reply never acts twice.
deliver(Instance, Store, #{kind := Kind, workflow_id := W} = Watch, EventId, Type, Event) ->
    case loom_store:get(Store, projects, W) of
        {ok, P} ->
            Meta = loom_workflow:metadata(P),
            Context = maps:get(context, Meta),
            CommandId = <<"evt-", (binary:encode_hex(crypto:hash(sha256,
                term_to_binary({Kind, W, maps:get(step_id, Watch, null), EventId})), lowercase))/binary>>,
            Base = #{schema_version => 1, command_id => CommandId, workflow_id => W,
                expected_revision => maps:get(revision, Meta)},
            case Kind of
                wait ->
                    Command = Base#{step_id => maps:get(step_id, Watch), signal_name => signal_name(Type), value => Event},
                    outcome(loom_control:signal(Instance, Context, Command), resumed);
                cancel ->
                    Command = Base#{reason => <<"cancel_on event ", Type/binary>>},
                    outcome(loom_control:cancel(Instance, Context, Command), cancelled)
            end;
        _ -> gone
    end.

outcome({ok, _}, Done) -> Done;
outcome({error, #{code := stale_revision}}, _) -> retry;
outcome(_, _) -> gone.

put_watch(Store, Scope, Type, Id, Watch) ->
    Current = watches(Store, Scope, Type),
    Live = case map_size(Current) >= ?MAX_WATCHES of
        true -> maps:filter(fun(_, W) -> live(Store, W) end, Current);
        false -> Current
    end,
    case map_size(Live) < ?MAX_WATCHES of
        true -> save(Store, Scope, Type, Live#{Id => Watch#{scope => Scope}});
        false -> error({loom_lifecycle, event_watch_limit_reached})
    end.

live(Store, #{kind := wait, task_id := T}) ->
    case loom_store:get(Store, tasks, T) of {ok, #task{status = waiting_signal}} -> true; _ -> false end;
live(Store, #{kind := cancel, workflow_id := W}) ->
    case loom_store:get(Store, projects, W) of
        {ok, #project{status = S}} -> not lists:member(S, [completed, failed, cancelled, rejected]);
        _ -> false
    end.

remove(Store, Scope, Type, Id) ->
    loom_store:transaction(Store, fun() -> save(Store, Scope, Type, maps:remove(Id, watches(Store, Scope, Type))) end).

watches(Store, Scope, Type) ->
    case loom_store:get(Store, capacity_controls, {event_watches, Scope, Type}) of
        {ok, #capacity_control{data = #{watches := Watches}}} -> Watches;
        _ -> #{}
    end.

save(Store, Scope, Type, Watches) ->
    ok = loom_store:put(Store, capacity_controls,
        #capacity_control{id = {event_watches, Scope, Type}, data = #{version => 1, watches => Watches}}).
