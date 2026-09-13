%% Durable loom_store_backend implementation using Mnesia disc_copies
%% tables. Opt-in: loom_store_ets remains the default backend. Every
%% entity table holds exactly one record type, mirroring loom_store_ets's
%% own convention, so each maps onto one Mnesia table keyed by that
%% record's first field (its `id`).
-module(loom_store_mnesia).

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

-define(EVENTS_TABLE, events).
-define(COUNTERS_TABLE, loom_mnesia_counters).
-define(COUNTER_KEY, global).

%% {LogicalName, RecordName, Attributes} for every entity table, including
%% events. record_info/2 is a compile-time construct: it needs the record
%% name as a literal atom, so this list is written out rather than built
%% dynamically. LogicalName is the atom callers pass to loom_store:put/2 and
%% friends; the actual Mnesia table is named differently (mnesia_table/1) —
%% Mnesia's disc_copies tables are backed by an ETS table of the same name,
%% and loom_store_ets already owns plain, permanent named ETS tables called
%% `projects`, `tasks`, etc., in the same node-wide ETS namespace. Reusing
%% those names for Mnesia tables collides with them whenever both backends'
%% code has run in the same VM (as every eunit run does).
-define(TABLE_SPECS, [
    {projects, project, record_info(fields, project)},
    {tasks, task, record_info(fields, task)},
    {reviews, review, record_info(fields, review)},
    {notifications, notification, record_info(fields, notification)},
    {executions, execution, record_info(fields, execution)},
    {merges, merge, record_info(fields, merge)},
    {cost_ledger, cost_ledger_entry, record_info(fields, cost_ledger_entry)},
    {context_items, context_item, record_info(fields, context_item)},
    {intakes, intake, record_info(fields, intake)},
    {?EVENTS_TABLE, event, record_info(fields, event)}
]).

mnesia_table(LogicalName) ->
    list_to_atom("loom_mnesia_" ++ atom_to_list(LogicalName)).

init() ->
    ok = ensure_schema(),
    {ok, _} = application:ensure_all_started(mnesia),
    TableNames = [begin
        MnesiaTable = mnesia_table(Table),
        ensure_table(MnesiaTable, RecordName, Attributes),
        MnesiaTable
    end || {Table, RecordName, Attributes} <- ?TABLE_SPECS],
    ok = ensure_counters_table(),
    ok = mnesia:wait_for_tables([?COUNTERS_TABLE | TableNames], 10000),
    ok.

%% create_schema must run before mnesia starts, or it fails against an
%% already-running schema-less node; ignore only the "already there" case
%% so a genuine failure (e.g. a bad configured dir) still surfaces.
ensure_schema() ->
    case mnesia:create_schema([node()]) of
        ok -> ok;
        {error, {_, {already_exists, _}}} -> ok
    end.

ensure_table(MnesiaTable, RecordName, Attributes) ->
    case mnesia:create_table(MnesiaTable, [
        {disc_copies, [node()]},
        {record_name, RecordName},
        {attributes, Attributes},
        {type, set}
    ]) of
        {atomic, ok} -> ok;
        {aborted, {already_exists, MnesiaTable}} -> ok
    end.

%% A single durable, monotonically increasing counter backs both next_id/1
%% and next_event_id/0, the same way erlang:unique_integer/1 backs both in
%% loom_store_ets — but that counter resets on every VM restart, which is
%% fatal here: next_event_id/0's value orders events (list_events/1 sorts by
%% it), so a reset would sort new events before old ones, and a reused
%% integer would silently overwrite an old record via mnesia:write/1 in a
%% `set` table. dirty_update_counter on a disc_copies table still writes
%% through Mnesia's disk log, so it stays durable despite being "dirty".
ensure_counters_table() ->
    case mnesia:create_table(?COUNTERS_TABLE, [
        {disc_copies, [node()]},
        {attributes, [key, value]},
        {type, set}
    ]) of
        {atomic, ok} -> ok;
        {aborted, {already_exists, ?COUNTERS_TABLE}} -> ok
    end.

next_counter() ->
    mnesia:dirty_update_counter(?COUNTERS_TABLE, ?COUNTER_KEY, 1).

put(Table, Record) ->
    ok = mnesia:dirty_write(mnesia_table(Table), Record).

get(Table, Key) ->
    case mnesia:dirty_read(mnesia_table(Table), Key) of
        [Record] -> {ok, Record};
        [] -> {error, not_found}
    end.

list(Table) ->
    MnesiaTable = mnesia_table(Table),
    mnesia:dirty_match_object(MnesiaTable, mnesia:table_info(MnesiaTable, wild_pattern)).

delete(Table, Key) ->
    ok = mnesia:dirty_delete(mnesia_table(Table), Key).

append_event(Event) ->
    ok = mnesia:dirty_write(mnesia_table(?EVENTS_TABLE), Event).

list_events(ProjectId) ->
    MnesiaTable = mnesia_table(?EVENTS_TABLE),
    All = mnesia:dirty_match_object(MnesiaTable, mnesia:table_info(MnesiaTable, wild_pattern)),
    Filtered = [E || E <- All, E#event.project_id =:= ProjectId],
    lists:sort(fun(A, B) -> A#event.id =< B#event.id end, Filtered).

next_id(Prefix) ->
    N = next_counter(),
    iolist_to_binary(io_lib:format("~s-~b", [Prefix, N])).

next_event_id() ->
    next_counter().
