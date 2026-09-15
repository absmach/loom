%% In-memory loom_store_backend implementation using named public ETS
%% tables. No durability, no crash recovery — that's the deferred
%% PostgreSQL-backed backend (PRD §29-30). Every record's first field is
%% `id`, so a single {keypos, 2} works uniformly across entity tables.
-module(loom_store_ets).

-behaviour(loom_store_backend).

-include("loom_store.hrl").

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

-define(TABLES, [projects, tasks, reviews, notifications, executions, merges, cost_ledger, context_items, intakes]).
-define(EVENTS_TABLE, events).

%% This backend is explicitly "no durability, no crash recovery" (see module
%% doc above), so init/0 gives a genuinely fresh, empty store on every call —
%% including a call against tables a previous init/0 already created (named
%% public ETS tables outlive the process that created them). Every test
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
