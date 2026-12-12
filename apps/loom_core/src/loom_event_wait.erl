%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Event correlation for running workflows. A journaled step can wait in code for
%% the next published event of a type whose payload matches a filter, and a
%% definition's `cancel_on` cancels a run when an event matching values from its
%% input is published. Watches are indexed per scope and event type; publishing
%% an event delivers it to every matching watch. Only events published after a
%% watch was recorded count.
%%
%% An event that matched a watch is delivered, or its run or wait ended first. When
%% it cannot be delivered yet (the run is suspended or restarting, its step is still
%% pausing), it is held on the watch and delivered again once a second
%% (redeliver/2), also after a restart. One the run can never take (too large for
%% it, or its policy forbids it) is reported to the publisher, and the watch stays.
-module(loom_event_wait).
-include_lib("loom_store/include/loom_store.hrl").
-export([watch_wait/5, watch_cancel/2, dispatch/4, redeliver/2, signal_name/1, take_held/3, held_event/4, unwatch/3]).

-define(MAX_WATCHES, 1000).
%% The watches holding an event that is delivered again: {Scope, Type, Id}.
-define(PENDING, event_watches_pending).
%% At most this many of them per tick; the rest take turns.
-define(REDELIVER, 64).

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
%% runs resumed and cancelled now, and those that could not take it. A watch is removed once delivered, or when its
%% run no longer waits for it.
dispatch(_, Options, Scope, #{event_id := EventId, type := Type, payload := Payload}) ->
    Store = loom_services:store(Options),
    Event = #{<<"id">> => EventId, <<"type">> => Type, <<"payload">> => Payload},
    %% A held event already answers its watch: the first matching event wins.
    Results = [{maps:get(workflow_id, Watch), deliver(Options, Store, Scope, Type, Id, Watch, Event)}
        || {Id, Watch} <- maps:to_list(watches(Store, Scope, Type)), not is_map_key(held, Watch), matches(Watch, Payload)],
    #{resumed => [W || {W, resumed} <- Results], cancelled => [W || {W, cancelled} <- Results],
        refused => [#{workflow_id => W, code => Code} || {W, {refused, Code}} <- Results]}.

%% Once a second (loom_instance_recovery): deliver held events again.
redeliver(_, Options) ->
    Store = loom_services:store(Options),
    case pending(Store) of
        [] -> ok;
        All ->
            {Now, Later} = lists:split(min(?REDELIVER, length(All)), All),
            lists:foreach(fun({Scope, Type, Id}) ->
                case maps:find(Id, watches(Store, Scope, Type)) of
                    {ok, #{held := Event} = Watch} -> deliver(Options, Store, Scope, Type, Id, Watch, Event);
                    _ -> ok
                end
            end, Now),
            %% Drop what was settled, here or by the step itself.
            loom_store:transaction(Store, fun() ->
                Current = pending(Store),
                Kept = [P || P <- Current, not lists:member(P, Now)] ++ [P || P = {Scope, Type, Id} <- Now,
                    lists:member(P, Current), is_map_key(held, maps:get(Id, watches(Store, Scope, Type), #{}))],
                case Kept =:= Current orelse (Later =:= [] andalso lists:sort(Kept) =:= lists:sort(Current)) of
                    true -> ok;
                    false -> save_pending(Store, Kept)
                end
            end)
    end.

matches(#{kind := wait, filter := Filter}, Payload) ->
    lists:all(fun(F) -> loom_condition:matches(F, Payload) end, Filter);
matches(#{kind := cancel, match := Match} = Watch, Payload) ->
    lists:all(fun({Path, Value}) -> Value =/= missing andalso loom_condition:lookup(Path, Payload) =:= Value end, Match)
        andalso lists:all(fun(F) -> loom_condition:matches(F, Payload) end, maps:get(filter, Watch, [])).

%% Act as the run's own context, with a command ID derived from the event, so a
%% republished event or a lost reply never acts twice. `seen`: the step already
%% took this event at an earlier wait; its watch goes on waiting for another, as it
%% does when the run could not take this one.
deliver(Options, Store, Scope, Type, Id, #{kind := Kind} = Watch, Event) ->
    Result = case Kind of
        wait -> deliver_wait(Options, Store, Scope, Type, Id, Watch, Event, 3);
        cancel -> deliver_cancel(Options, Store, Scope, Type, Id, Event)
    end,
    case Result of
        held -> ok;
        seen -> release(Store, Scope, Type, Id);
        {refused, _} -> release(Store, Scope, Type, Id);
        _ -> remove(Store, Scope, Type, Id)
    end,
    Result.

command(Kind, W, Step, #{<<"id">> := EventId}) ->
    #{schema_version => 1, workflow_id => W, command_id => <<"evt-", (binary:encode_hex(crypto:hash(sha256,
        term_to_binary({Kind, W, Step, EventId})), lowercase))/binary>>}.

call(Type, Options, P, Command) ->
    {loom_service, Registry, _} = maps:get(job_sup, Options),
    loom_control:deliver(Type, Registry, Options, maps:get(context, loom_workflow:metadata(P)), Command).

%% What a refused command means: the run cannot take this event, is no longer there
%% for any, or may take it later.
refusal(Code) when Code =:= forbidden; Code =:= output_limit_exceeded; Code =:= idempotency_conflict -> {refused, Code};
refusal(Code) when Code =:= not_found; Code =:= archived; Code =:= wait_expired; Code =:= wait_closed -> gone;
refusal(_) -> later.

%% A suspended run with an effect still unknown refuses a cancel, as it does an
%% operator's. It is asked again once that is settled, not once a second: each
%% try consults the host's policy.
deliver_cancel(Options, Store, Scope, Type, {cancel, W, _} = Id, Event) ->
    case loom_store:get(Store, projects, W) of
        {ok, P} ->
            Ready = P#project.status =/= suspended orelse loom_admission_hold:cancellable(P,
                loom_store:workflow_records(Store, executions, W), Options),
            case {ending(P), Ready} of
                {true, _} -> gone;
                {false, false} -> hold(Store, Scope, Type, Id, Event);
                {false, true} ->
                    Command = (command(cancel, W, null, Event))#{reason => <<"cancel_on event ", Type/binary>>},
                    case call(cancel, Options, P, Command) of
                        {ok, _} -> cancelled;
                        {error, #{code := Code}} ->
                            case refusal(Code) of
                                later -> hold(Store, Scope, Type, Id, Event);
                                Refusal -> Refusal
                            end
                    end
            end;
        _ -> gone
    end.

%% Signal the step waiting at this watch's wait. A signal that is refused for now
%% is held: the step takes it in its pause commit if it was still pausing, when it
%% pauses here again once its run resumes or restarts, or from redeliver/2.
deliver_wait(Options, Store, Scope, Type, {wait, W, T, Key} = Id, #{step_id := Step} = Watch, Event, Tries) ->
    case loom_store:read_transaction(Store, fun() -> at_wait(Store, Id, Event) end) of
        {ok, P} ->
            Command = (command(wait, W, Step, Event))#{step_id => Step, signal_name => signal_name(Type),
                wait_key => Key, value => Event},
            case call(signal, Options, P, Command) of
                {ok, _} -> resumed;
                {error, #{code := Code}} ->
                    Outcome = case refusal(Code) of
                        later -> hold(Store, Scope, Type, Id, Event);
                        Refusal -> Refusal
                    end,
                    case Outcome of
                        held when Tries > 1 ->
                            %% Paused since: deliver it now rather than at the next tick.
                            case loom_store:get(Store, tasks, T) of
                                {ok, #task{status = waiting_signal}} when Code =:= signal_not_waiting ->
                                    deliver_wait(Options, Store, Scope, Type, Id, Watch, Event, Tries - 1);
                                _ -> held
                            end;
                        _ -> Outcome
                    end
            end;
        Other -> Other
    end.

%% The run, if the step's open wait is the one this watch was recorded for (up to
%% v0.3.0 a timeout left its watch behind).
at_wait(Store, {wait, W, T, Key}, Event) ->
    case {loom_store:get(Store, projects, W), loom_store:get(Store, tasks, T)} of
        {{ok, P}, {ok, Task}} ->
            case open_wait(Store, P, Task) of
                Key ->
                    %% The size is checked here too: a held event is taken as it is.
                    case {ending(P), taken(loom_store:journal_entries(Store, W, T), Event), fits(P, Event)} of
                        {true, _, _} -> gone;
                        {false, true, _} -> seen;
                        {false, false, false} -> {refused, output_limit_exceeded};
                        {false, false, true} -> {ok, P}
                    end;
                _ -> gone
            end;
        _ -> gone
    end.

fits(P, Event) ->
    iolist_size(json:encode(Event)) =<
        maps:get(max_output_bytes, maps:get(limits, maps:get(definition, loom_workflow:metadata(P)))).

%% The key of the wait the step is at. One an operator ended (resolve_step) is at
%% none, though its entry stays open. Stopping a run to suspend it ends its steps
%% too, but those return to their waits when it resumes.
open_wait(Store, P, #task{status = Status} = Task) ->
    Ended = P#project.status =:= active andalso loom_workflow:terminal(Status),
    case Ended orelse loom_journal:waiting_entry(Store, Task) of
        #journal_entry{data = #{key := Key}} -> Key;
        _ -> none
    end.

%% Whether an earlier wait of the step was answered by this event.
taken(Entries, #{<<"id">> := EventId, <<"type">> := Type}) ->
    Name = signal_name(Type),
    lists:any(fun
        (#journal_entry{data = #{status := completed, signal_name := N, result := #{<<"id">> := Id}}}) ->
            N =:= Name andalso Id =:= EventId;
        (#journal_entry{data = #{status := completed, any := Branches,
                result := #{<<"name">> := Branch, <<"value">> := #{<<"id">> := Id}}}}) ->
            Id =:= EventId andalso [B || B = #{kind := event, name := N, event_type := T} <- Branches,
                N =:= Branch, T =:= Type] =/= [];
        (_) -> false
    end, Entries).

%% Finished, or stopping for good. A run stopping to be suspended may go on.
ending(#project{status = cancelling} = P) ->
    maps:get(stop_target, loom_workflow:metadata(P), cancelled) =/= suspended;
ending(#project{status = Status}) -> loom_workflow:terminal(Status) orelse Status =:= rejected.

%% Keep the event on its watch. Serializes with the commit that ends the wait,
%% which removes the watch: then there is nothing to hold.
hold(Store, Scope, Type, Id, Event) ->
    loom_store:transaction(Store, fun() ->
        Watches = watches(Store, Scope, Type),
        case maps:find(Id, Watches) of
            {ok, Watch} ->
                case Watch of
                    #{held := Event} -> ok;
                    _ -> save(Store, Scope, Type, Watches#{Id => Watch#{held => Event}})
                end,
                Pending = pending(Store), Entry = {Scope, Type, Id},
                case lists:member(Entry, Pending) of
                    true -> ok;
                    false -> save_pending(Store, Pending ++ [Entry])
                end,
                held;
            error -> gone
        end
    end).

%% Keep the watch for another event.
release(Store, Scope, Type, Id) ->
    loom_store:transaction(Store, fun() ->
        Watches = watches(Store, Scope, Type),
        case Watches of
            #{Id := #{held := _} = Watch} -> save(Store, Scope, Type, Watches#{Id => maps:remove(held, Watch)});
            _ -> ok
        end
    end).

pending(Store) ->
    case loom_store:get(Store, capacity_controls, ?PENDING) of
        {ok, #capacity_control{data = #{watches := Ids}}} -> Ids;
        _ -> []
    end.

save_pending(Store, Ids) ->
    ok = loom_store:put(Store, capacity_controls,
        #capacity_control{id = ?PENDING, data = #{version => 1, watches => Ids}}).

put_watch(Store, Scope, Type, Id, Watch) ->
    Current = watches(Store, Scope, Type),
    Live = case map_size(Current) >= ?MAX_WATCHES of
        true -> maps:filter(fun(K, W) -> live(Store, K, W) end, Current);
        false -> Current
    end,
    case map_size(Live) < ?MAX_WATCHES of
        true -> save(Store, Scope, Type, Live#{Id => Watch#{scope => Scope}});
        false -> error({loom_lifecycle, event_watch_limit_reached})
    end.

%% A wait still open counts whatever its step's status: the step may be pausing,
%% or its run suspended.
live(Store, {wait, W, T, Key}, _) ->
    case {loom_store:get(Store, projects, W), loom_store:get(Store, tasks, T)} of
        {{ok, P}, {ok, Task}} ->
            not ending(P) andalso open_wait(Store, P, Task) =:= Key;
        _ -> false
    end;
live(Store, {cancel, W, _}, _) ->
    case loom_store:get(Store, projects, W) of
        {ok, P} -> not ending(P);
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
