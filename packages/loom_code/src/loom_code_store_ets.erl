%% Ephemeral storage. Legacy calls retain named tables for standalone tests;
%% explicit handles use unnamed tables owned by the calling instance supervisor.
-module(loom_code_store_ets).

-behaviour(loom_code_store_backend).

-include("loom_code_store.hrl").

-export([
    init/0,
    put/2,
    get/2,
    list/1,
    delete/2,
    append_event/1,
    list_events/1,
    next_id/1,
    next_event_id/0
]).

-export([open/0, put/3, get/3, list/2, delete/3, append_event/2, list_events/2, next_id/2, next_event_id/1]).

-define(TABLES, [projects, tasks, reviews, notifications, executions, merges, cost_ledger, context_items, intakes]).
-define(EVENTS_TABLE, events).

%% This backend is explicitly "no durability, no crash recovery" (see module
%% doc above), so init/0 gives a genuinely fresh, empty store on every call —
%% including calls against named tables still owned by an earlier caller. Every test
%% fixture across the suite calls this expecting exactly that: a clean slate,
%% not "create only if missing." Most tests never notice the difference
%% (each uses its own generated ids), but anything that aggregates across a
%% whole table (a global budget sum, cost-ledger reconstruction, a status
%% query keyed by a fixed project id) would otherwise see residual data left
%% behind by an earlier, unrelated test in the same `rebar3 eunit` run.
init() ->
    lists:foreach(fun(T) -> ensure_table(T, set) end, ?TABLES),
    ensure_table(?EVENTS_TABLE, ordered_set),
    ok.

ensure_table(Name, Type) ->
    case ets:info(Name) of
        undefined -> ets:new(Name, [named_table, public, Type, {keypos, 2}]);
        _ -> ets:delete_all_objects(Name)
    end,
    ok.

put(Table, Record) ->
    true = ets:insert(Table, Record),
    ok.

get(Table, Key) ->
    case ets:lookup(Table, Key) of
        [Record] -> {ok, Record};
        [] -> {error, not_found}
    end.

list(Table) ->
    ets:tab2list(Table).

delete(Table, Key) ->
    true = ets:delete(Table, Key),
    ok.

append_event(Event) ->
    true = ets:insert(?EVENTS_TABLE, Event),
    ok.

list_events(ProjectId) ->
    Events = ets:tab2list(?EVENTS_TABLE),
    Filtered = [E || E <- Events, E#event.project_id =:= ProjectId],
    lists:sort(fun(A, B) -> A#event.id =< B#event.id end, Filtered).

next_id(Prefix) ->
    N = erlang:unique_integer([positive, monotonic]),
    iolist_to_binary(io_lib:format("~s-~b", [Prefix, N])).

next_event_id() ->
    erlang:unique_integer([positive, monotonic]).

%% Called by the owning instance supervisor. Its lifetime owns all these tables;
%% a service restart preserves them, while stopping the instance releases them.
open() ->
    Tables = maps:from_list([{Name, ets:new(Name, [public, set, {keypos, 2}])}
        || Name <- [?EVENTS_TABLE | ?TABLES]]),
    Counter = ets:new(loom_instance_counter, [public, set]),
    {ok, {?MODULE, Tables#{counter => Counter}}}.

put(Handle, Table, Record) -> true = ets:insert(table(Handle, Table), Record), ok.
get(Handle, Table, Key) ->
    case ets:lookup(table(Handle, Table), Key) of
        [Record] -> {ok, Record};
        [] -> {error, not_found}
    end.
list(Handle, Table) -> ets:tab2list(table(Handle, Table)).
delete(Handle, Table, Key) -> true = ets:delete(table(Handle, Table), Key), ok.
append_event(Handle, Event) -> put(Handle, events, Event).
list_events(Handle, ProjectId) ->
    lists:sort(fun(A, B) -> A#event.id < B#event.id end,
        [E || E <- list(Handle, events), E#event.project_id =:= ProjectId]).
next_id(Handle, Prefix) ->
    iolist_to_binary(io_lib:format("~s-~b", [Prefix, next_event_id(Handle)])).
next_event_id(Handle) -> ets:update_counter(table(Handle, counter), sequence, 1, {sequence, 0}).
table({?MODULE, Tables}, Name) -> maps:get(Name, Tables).
