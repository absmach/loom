%% Event correlation for running workflows. A journaled step can wait in code for
%% the next published event of a type whose payload matches a filter, and a
%% definition's `cancel_on` cancels a run when an event matching values from its
%% input is published. Watches are indexed per scope and event type; publishing
%% an event delivers it to every matching watch. Only events published after a
%% watch was recorded count.
-module(loom_event_wait).
-include_lib("loom_store/include/loom_store.hrl").
-export([watch_wait/5, watch_cancel/2, dispatch/4, signal_name/1, take_held/3, held_event/4, unwatch/3]).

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
%% Each compares event payload paths with values taken from the run input, and
%% applies the entry's `filter` conditions to the payload.
watch_cancel(Store, #project{id = Id} = P) ->
    W = loom_workflow:metadata(P),
    Input = maps:get(input, maps:get(submission, W), #{}),
    Scope = maps:get(scope, maps:get(context, W)),
    lists:foreach(fun({N, #{event_type := Type} = C}) ->
        Match = [{Event, loom_condition:lookup(In, Input)} || #{event := Event, input := In} <- maps:get(match, C, [])],
        put_watch(Store, Scope, Type, {cancel, Id, N},
            #{kind => cancel, workflow_id => Id, match => Match, filter => maps:get(filter, C, [])})
    end, lists:enumerate(maps:get(cancel_on, maps:get(definition, W), []))).

%% Deliver a published event to every matching watch in its scope. Returns the
%% runs resumed and cancelled. A watch is removed once delivered, or when its run
%% no longer waits for it.
dispatch(Instance, Options, Scope, #{event_id := EventId, type := Type, payload := Payload}) ->
    Store = loom_services:store(Options),
    Watches = maps:to_list(watches(Store, Scope, Type)),
    Event = #{<<"id">> => EventId, <<"type">> => Type, <<"payload">> => Payload},
    %% A held event already answers its watch: the first matching event wins.
    Results = [{Id, deliver(Instance, Store, Id, Watch, EventId, Type, Event)}
        || {Id, Watch} <- Watches, not is_map_key(held, Watch), matches(Watch, Payload)],
    lists:foreach(fun({Id, Result}) ->
        lists:member(Result, [retry, held]) orelse remove(Store, Scope, Type, Id) end, Results),
    #{resumed => [maps:get(workflow_id, W) || {Id, resumed} <- Results, {ok, W} <- [maps:find(Id, maps:from_list(Watches))]],
      cancelled => [maps:get(workflow_id, W) || {Id, cancelled} <- Results, {ok, W} <- [maps:find(Id, maps:from_list(Watches))]]}.

matches(#{kind := wait, filter := Filter}, Payload) ->
    lists:all(fun(F) -> loom_condition:matches(F, Payload) end, Filter);
matches(#{kind := cancel, match := Match} = Watch, Payload) ->
    lists:all(fun({Path, Value}) -> Value =/= missing andalso loom_condition:lookup(Path, Payload) =:= Value end, Match)
        andalso lists:all(fun(F) -> loom_condition:matches(F, Payload) end, maps:get(filter, Watch, [])).

%% Act as the run's own context, with a command ID derived from the event, so a
%% republished event or a lost reply never acts twice.
deliver(Instance, Store, Id, #{kind := Kind, workflow_id := W} = Watch, EventId, Type, Event) ->
    case loom_store:get(Store, projects, W) of
        {ok, P} ->
            Meta = loom_workflow:metadata(P),
            Context = maps:get(context, Meta),
            CommandId = <<"evt-", (binary:encode_hex(crypto:hash(sha256,
                term_to_binary({Kind, W, maps:get(step_id, Watch, null), EventId})), lowercase))/binary>>,
            Base = #{schema_version => 1, command_id => CommandId, workflow_id => W,
                expected_revision => maps:get(revision, Meta)},
            case Kind of
                wait -> deliver_wait(Instance, Store, Id, Watch, Type, Event, CommandId, 3);
                cancel ->
                    Command = Base#{reason => <<"cancel_on event ", Type/binary>>},
                    outcome(loom_control:cancel(Instance, Context, Command), cancelled)
            end;
        _ -> gone
    end.

%% Signal the waiting step, re-reading the revision when the run moved on. A step
%% that recorded its wait but has not paused yet gets the event held instead.
%% A signal names the step and event type, not the wait, so a watch whose wait is
%% over (up to v0.3.0 a timeout left it behind) must not signal: the step may be
%% at a later wait for the same type with another filter. The revision read with
%% the wait keeps the step there until the signal commits.
%% Only the first try uses the event's own command ID; a later try follows a
%% refused one, which changed nothing.
deliver_wait(Instance, Store, Id, #{workflow_id := W} = Watch, Type, Event, CommandId, Tries) ->
    case loom_store:read_transaction(Store, fun() -> at_wait(Store, Id) end) of
        {ok, P} ->
            Meta = loom_workflow:metadata(P),
            Command = #{schema_version => 1, workflow_id => W, expected_revision => maps:get(revision, Meta),
                command_id => case Tries of 3 -> CommandId; N -> <<CommandId/binary, "-", (integer_to_binary(N))/binary>> end,
                step_id => maps:get(step_id, Watch), signal_name => signal_name(Type), value => Event},
            case {loom_control:signal(Instance, maps:get(context, Meta), Command), Tries > 1} of
                {{error, #{code := stale_revision}}, true} ->
                    deliver_wait(Instance, Store, Id, Watch, Type, Event, CommandId, Tries - 1);
                %% A suspended run takes no signal; resumed, its step pauses at
                %% this wait again and takes the event then.
                {{error, #{code := workflow_not_active}}, _} when P#project.status =:= suspended ->
                    hold(Store, Id, Watch, Type, Event, stopped);
                {{error, #{code := signal_not_waiting}}, true} ->
                    case hold(Store, Id, Watch, Type, Event, running) of
                        paused -> deliver_wait(Instance, Store, Id, Watch, Type, Event, CommandId, Tries - 1);
                        Held -> Held
                    end;
                %% The run's coordinator is not up (an instance restarting): keep
                %% the event on the watch, where the step finds it when it is
                %% reattached (loom_task), and try once more.
                {{error, #{code := unavailable}}, _} ->
                    case hold(Store, Id, Watch, Type, Event, waiting) of
                        held when Tries > 1 ->
                            timer:sleep(100),
                            deliver_wait(Instance, Store, Id, Watch, Type, Event, CommandId, Tries - 1);
                        Held -> Held
                    end;
                {Reply, _} -> outcome(Reply, resumed)
            end;
        _ -> gone
    end.

%% The run, if the step's open wait is the one this watch was recorded for.
at_wait(Store, {wait, W, T, Key}) ->
    case {loom_store:get(Store, projects, W), loom_store:get(Store, tasks, T)} of
        {{ok, P}, {ok, Task}} ->
            case loom_journal:waiting_entry(Store, Task) of
                #journal_entry{data = #{key := Key}} -> {ok, P};
                _ -> gone
            end;
        _ -> gone
    end.

%% The step recorded its wait but has not paused yet (its attempt is still
%% ending). Keep the event on the watch; the step takes it in its pause commit.
%% If it paused meanwhile, deliver again; both checks serialize with that commit.
%% With `waiting`, a step already paused on it also gets the event held: its
%% coordinator could not take it. With `stopped` (its run is suspended), so does
%% a step whose open wait is still this one, whatever its status meanwhile.
hold(Store, Id, #{task_id := T, scope := Scope}, Type, Event, Mode) ->
    loom_store:transaction(Store, fun() ->
        case {loom_store:get(Store, tasks, T), maps:find(Id, watches(Store, Scope, Type))} of
            {{ok, Task}, {ok, Current}} when Mode =:= stopped ->
                case loom_journal:waiting_entry(Store, Task) of
                    #journal_entry{data = #{key := Key}} when element(4, Id) =:= Key ->
                        save(Store, Scope, Type, (watches(Store, Scope, Type))#{Id => Current#{held => Event}}),
                        held;
                    _ -> gone
                end;
            {{ok, #task{status = waiting_signal}}, {ok, Current}} when Mode =:= waiting ->
                save(Store, Scope, Type, (watches(Store, Scope, Type))#{Id => Current#{held => Event}}),
                held;
            {{ok, #task{status = waiting_signal}}, _} -> paused;
            {{ok, #task{status = running} = Task}, {ok, Current}} ->
                case loom_journal:waiting_entry(Store, Task) of
                    #journal_entry{data = #{key := Key}} when element(4, Id) =:= Key ->
                        save(Store, Scope, Type, (watches(Store, Scope, Type))#{Id => Current#{held => Event}}),
                        held;
                    _ -> gone
                end;
            _ -> gone
        end
    end).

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

%% In a step's pause commit: the event held for its event wait, if one arrived
%% before it paused. Removes the watch and returns the completed entry.
take_held(Store, T, #{key := Key, signal_name := <<"event:", Type/binary>>}) ->
    case held_event(Store, T, Key, Type) of
        {ok, Event} -> loom_journal:resolve_waiting(Store, T, Event, #{wait_outcome => signalled});
        none -> none
    end;
take_held(_, _, _) -> none.

%% The event held for wait `Key` of type `Type`, removing its watch, or none.
held_event(Store, #task{project_id = W} = T, Key, Type) ->
    Scope = scope(Store, W),
    Id = {wait, W, T#task.id, Key},
    Watches = watches(Store, Scope, Type),
    case maps:find(Id, Watches) of
        {ok, #{held := Event}} ->
            save(Store, Scope, Type, maps:remove(Id, Watches)),
            {ok, Event};
        _ -> none
    end.

%% A wait finished, however it ended: it (each event branch of a wait_any) no
%% longer watches. In a transaction of its own when the caller has none (a
%% timeout): every run of the scope keeps its watches in the same record.
unwatch(Store, #task{project_id = W} = T, #{key := Key} = Wait) ->
    Types = case Wait of
        #{any := Branches} -> [Type || #{kind := event, event_type := Type} <- Branches];
        #{signal_name := <<"event:", Type/binary>>} -> [Type];
        _ -> []
    end,
    case Types of
        [] -> ok;
        _ -> loom_store:transaction(Store, fun() ->
            Scope = scope(Store, W), Id = {wait, W, T#task.id, Key},
            lists:foreach(fun(Type) ->
                Watches = watches(Store, Scope, Type),
                case maps:is_key(Id, Watches) of
                    true -> save(Store, Scope, Type, maps:remove(Id, Watches));
                    false -> ok
                end
            end, Types)
        end)
    end.

scope(Store, W) ->
    {ok, P} = loom_store:get(Store, projects, W),
    maps:get(scope, maps:get(context, loom_workflow:metadata(P))).
