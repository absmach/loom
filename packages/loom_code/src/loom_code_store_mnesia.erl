%% Durable loom_code_store_backend implementation using Mnesia disc_copies
%% tables. Opt-in: loom_code_store_ets remains the default backend. Every
%% entity table holds exactly one record type, mirroring loom_code_store_ets's
%% own convention, so each maps onto one Mnesia table keyed by that
%% record's first field (its `id`).
-module(loom_code_store_mnesia).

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
-export([open/1, put/3, get/3, list/2, delete/3, append_event/2,
    list_events/2, next_id/2, next_event_id/1]).

%% Dedicated tables preserve all existing standalone table layouts. Instances
%% share Mnesia infrastructure, but entity keys, indexes and counters are scoped.
-define(SCOPED_RECORDS, loom_scoped_records).
-define(SCOPED_COUNTERS, loom_scoped_counters).

open(InstanceId) when is_binary(InstanceId), byte_size(InstanceId) > 0, byte_size(InstanceId) =< 256 ->
    case unicode:characters_to_binary(InstanceId, utf8, utf8) =:= InstanceId of
        false -> {error, invalid_instance_id};
        true ->
            case ensure_scoped_tables() of
                ok -> {ok, {?MODULE, InstanceId}};
                {error, _} = Error -> Error
            end
    end;
open(_) -> {error, invalid_instance_id}.

ensure_scoped_tables() ->
    %% Schema directory and node identity are host-owned. Never stop, clear or
    %% reconfigure a running Mnesia instance here.
    case ensure_schema() of
        ok ->
            case application:ensure_all_started(mnesia) of
                {ok, _} ->
                    try
                        ok = scoped_table(?SCOPED_RECORDS, loom_scoped_record,
                            [key, namespace, value], [{index, [namespace]}]),
                        ok = scoped_table(?SCOPED_COUNTERS, loom_scoped_counter, [key, value], []),
                        ok = mnesia:wait_for_tables([?SCOPED_RECORDS, ?SCOPED_COUNTERS], 10000),
                        ok
                    catch
                        error:{badmatch, Reason} -> {error, {scoped_store_initialization, Reason}};
                        exit:Reason -> {error, {scoped_store_initialization, Reason}}
                    end;
                {error, Reason} -> {error, {mnesia_start, Reason}}
            end;
        {error, Reason} -> {error, {mnesia_schema, Reason}}
    end.

scoped_table(Table, RecordName, Attributes, Extra) ->
    case mnesia:create_table(Table, [{disc_copies, [node()]}, {type, set},
        {record_name, RecordName}, {attributes, Attributes} | Extra]) of
        {atomic, ok} -> ok;
        {aborted, {already_exists, Table}} ->
            %% Fail on incompatible existing data instead of interpreting it
            %% with new defaults. Explicit migrations will own future upgrades.
            case mnesia:wait_for_tables([Table], 10000) of
                ok ->
                    Valid = mnesia:table_info(Table, record_name) =:= RecordName andalso
                        mnesia:table_info(Table, attributes) =:= Attributes andalso
                        mnesia:table_info(Table, type) =:= set andalso
                        lists:member(node(), mnesia:table_info(Table, disc_copies)) andalso
                        (Table =/= ?SCOPED_RECORDS orelse lists:member(3, mnesia:table_info(Table, index))),
                    case Valid of true -> ok; false -> {error, {incompatible_table, Table}} end;
                Error -> Error
            end;
        {aborted, Reason} -> {error, Reason}
    end.

put({?MODULE, Instance}, Table, Record) ->
    ok = valid_scoped_record(Table, Record),
    mnesia:dirty_write(?SCOPED_RECORDS,
        {loom_scoped_record, {Instance, Table, element(2, Record)}, {Instance, Table}, Record}).

get({?MODULE, Instance}, Table, Key) ->
    ok = valid_scoped_table(Table),
    case mnesia:dirty_read(?SCOPED_RECORDS, {Instance, Table, Key}) of
        [{loom_scoped_record, _, _, Record}] -> {ok, Record};
        [] -> {error, not_found}
    end.

list({?MODULE, Instance}, Table) ->
    ok = valid_scoped_table(Table),
    [Record || {loom_scoped_record, _, _, Record} <-
        mnesia:dirty_index_read(?SCOPED_RECORDS, {Instance, Table}, namespace)].

delete({?MODULE, Instance}, Table, Key) ->
    ok = valid_scoped_table(Table),
    mnesia:dirty_delete(?SCOPED_RECORDS, {Instance, Table, Key}).

append_event(Handle, Event) -> put(Handle, events, Event).
list_events(Handle, ProjectId) ->
    lists:sort(fun(A, B) -> A#event.id < B#event.id end,
        [Event || Event <- list(Handle, events), Event#event.project_id =:= ProjectId]).
next_id(Handle, Prefix) ->
    iolist_to_binary(io_lib:format("~s-~b", [Prefix, next_event_id(Handle)])).
next_event_id({?MODULE, Instance}) ->
    mnesia:dirty_update_counter(?SCOPED_COUNTERS, Instance, 1).

-define(EVENTS_TABLE, events).
-define(COUNTERS_TABLE, loom_mnesia_counters).
-define(COUNTER_KEY, global).

%% {LogicalName, RecordName, Attributes} for every entity table, including
%% events. record_info/2 is a compile-time construct: it needs the record
%% name as a literal atom, so this list is written out rather than built
%% dynamically. LogicalName is the atom callers pass to loom_code_store:put/2 and
%% friends; the actual Mnesia table is named differently (mnesia_table/1) —
%% Mnesia's disc_copies tables are backed by an ETS table of the same name,
%% and loom_code_store_ets already owns plain, permanent named ETS tables called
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

valid_scoped_table(Table) ->
    case lists:keymember(Table, 1, ?TABLE_SPECS) of
        true -> ok;
        false -> error({unknown_table, Table})
    end.

valid_scoped_record(Table, Record) ->
    case lists:keyfind(Table, 1, ?TABLE_SPECS) of
        {_, Name, Attributes} when is_tuple(Record),
                tuple_size(Record) =:= length(Attributes) + 1,
                element(1, Record) =:= Name -> ok;
        false -> error({unknown_table, Table});
        _ -> error({invalid_record, Table})
    end.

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
        {error, {_, {already_exists, _}}} -> ok;
        {error, _} = Error -> Error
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
%% loom_code_store_ets — but that counter resets on every VM restart, which is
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
