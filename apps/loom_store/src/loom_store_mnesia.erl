%% Transactional disc_copies storage. Explicit instances share fixed physical
%% tables with scoped keys; legacy calls retain one table per entity type.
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
-export([open/1, put/3, get/3, list/2, delete/3, append_event/2,
    list_events/2, next_id/2, next_event_id/1]).
-export([capabilities/0, transaction/2, read_transaction/2, sync/0, workflow_range/5, workflow_executions/3, workflow_finishes/6]).

capabilities() -> #{conditional_commit => true, durable => true,
    acknowledgement => local_sync_log, schema_version => 9}.

transaction(_, Fun) ->
    case mnesia:is_transaction() of
        true -> Fun();
        false ->
            case mnesia:sync_transaction(Fun) of
                {atomic, Result} -> ok = mnesia:sync_log(), Result;
                {aborted, Reason} -> error({transaction_aborted, Reason})
            end
    end.

%% Command transactions retain write locks and the existing sync-log barrier.
%% Query snapshots use shared record locks; the flag is scoped to each retry.
read_transaction(Handle, Fun) ->
    case mnesia:is_transaction() of
        true -> Fun();
        false -> transaction(Handle, fun() ->
            Previous = erlang:put({?MODULE, read_only}, true),
            try Fun() after
                case Previous of undefined -> erlang:erase({?MODULE, read_only});
                    _ -> erlang:put({?MODULE, read_only}, Previous) end
            end
        end)
    end.
read_lock() -> case erlang:get({?MODULE, read_only}) of true -> read; _ -> write end.
ensure_writable() -> case erlang:get({?MODULE, read_only}) of true -> error(read_only_transaction); _ -> ok end.

sync() -> case mnesia:is_transaction() of true -> ok; false -> mnesia:sync_log() end.

read(Table, Key) ->
    case mnesia:is_transaction() of
        true -> mnesia:read(Table, Key, read_lock());
        false -> transaction(default, fun() -> mnesia:read(Table, Key, read) end)
    end.
write(Table, Record) ->
    ok = ensure_writable(),
    transaction(default, fun() -> mnesia:write(Table, Record, write) end).
remove(Table, Key) ->
    ok = ensure_writable(),
    transaction(default, fun() -> mnesia:delete(Table, Key, write) end).
counter(Table, Key, Tag) ->
    ok = ensure_writable(),
    transaction(default, fun() ->
        N = case mnesia:read(Table, Key, write) of [] -> 1; [{_, _, Value}] -> Value + 1 end,
        mnesia:write(Table, {Tag, Key, N}, write), N
    end).

%% Dedicated tables preserve all existing standalone table layouts. Instances
%% share Mnesia infrastructure, but entity keys, indexes and counters are scoped.
-define(SCOPED_RECORDS, loom_scoped_records).
-define(SCOPED_COUNTERS, loom_scoped_counters).
-define(SCOPED_SCHEMAS, loom_scoped_schemas).
-define(WORKFLOW_INDEX, loom_workflow_index).
-define(EXECUTION_INDEX, loom_execution_index).
-define(FINISH_INDEX, loom_finish_index).

open(InstanceId) when is_binary(InstanceId), byte_size(InstanceId) > 0, byte_size(InstanceId) =< 256 ->
    case unicode:characters_to_binary(InstanceId, utf8, utf8) =:= InstanceId of
        false -> {error, invalid_instance_id};
        true ->
            case ensure_scoped_tables() of
                ok ->
                    case ensure_version(InstanceId) of
                        ok -> {ok, {?MODULE, InstanceId}};
                        {error, _} = Error -> Error
                    end;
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
                        ok = scoped_table(?SCOPED_SCHEMAS, loom_scoped_schema, [key, version], []),
                        ok = scoped_table(?WORKFLOW_INDEX, loom_workflow_index, [key, value], [{type, ordered_set}]),
                        ok = scoped_table(?EXECUTION_INDEX, loom_execution_index, [key, value], [{type, ordered_set}]),
                        ok = scoped_table(?FINISH_INDEX, loom_finish_index, [key, value], [{type, ordered_set}]),
                        ok = mnesia:wait_for_tables([?SCOPED_RECORDS, ?SCOPED_COUNTERS, ?SCOPED_SCHEMAS, ?WORKFLOW_INDEX, ?EXECUTION_INDEX, ?FINISH_INDEX], 10000),
                        ok
                    catch
                        error:{badmatch, Reason} -> {error, {scoped_store_initialization, Reason}};
                        exit:Reason -> {error, {scoped_store_initialization, Reason}}
                    end;
                {error, Reason} -> {error, {mnesia_start, Reason}}
            end;
        {error, Reason} -> {error, {mnesia_schema, Reason}}
    end.

%% Version zero is the pre-transaction, scoped format. Upgrade only the named
%% instance, preserve its scope and IDs, and retain a host-readable backup.
%% Opening a newer schema fails closed; it never resets an existing database.
ensure_version(Instance) ->
    case read(?SCOPED_SCHEMAS, Instance) of
        [{loom_scoped_schema, Instance, Version}] when Version =:= 4; Version =:= 5; Version =:= 6; Version =:= 7; Version =:= 8; Version =:= 9 ->
            case check_existing_indexes(Instance) of
                ok -> case read(?FINISH_INDEX, {Instance, ready}) of
                    [{loom_finish_index, _, 4}] when Version =:= 9 -> ok;
                    [{loom_finish_index, _, 4}] -> migrate_capacity_controls(Instance, Version, 9);
                    _ -> {error, incomplete_finish_index}
                end;
                Error -> Error
            end;
        [{loom_scoped_schema, Instance, 3}] ->
            case check_existing_indexes(Instance) of
                ok -> case migrate_finish_index(Instance) of ok -> ensure_version(Instance); Error -> Error end;
                Error -> Error
            end;
        [{loom_scoped_schema, Instance, 2}] ->
            case check_workflow_index(Instance) of
                ok -> case migrate_execution_index(Instance) of ok -> ensure_version(Instance); Error -> Error end;
                Error -> Error
            end;
        [{loom_scoped_schema, Instance, 1}] ->
            case migrate_workflow_index(Instance) of ok -> ensure_version(Instance); Error -> Error end;
        [] -> case migrate_scoped(Instance) of ok -> ensure_version(Instance); Error -> Error end;
        [{loom_scoped_schema, Instance, Version}] -> {error, {unsupported_schema_version, Version}}
    end.
check_existing_indexes(Instance) ->
    case check_workflow_index(Instance) of
        ok -> case read(?EXECUTION_INDEX, {Instance, ready}) of
            [{loom_execution_index, _, 3}] -> ok;
            _ -> {error, incomplete_execution_index}
        end;
        Error -> Error
    end.

check_workflow_index(Instance) ->
    case read(?WORKFLOW_INDEX, {Instance, ready}) of
        [{loom_workflow_index, _, 2}] -> ok;
        _ -> {error, incomplete_workflow_index}
    end.

migrate_scoped(Instance) ->
    Rows = transaction(default, fun() ->
        mnesia:match_object(?SCOPED_RECORDS, {loom_scoped_record, {Instance, '_', '_'}, '_', '_'}, read)
    end),
    Backup = case Rows of
        [] -> ok;
        _ ->
            Name = "loom-before-schema-1-" ++ integer_to_list(erlang:system_time(nanosecond)) ++ ".backup",
            mnesia:backup(filename:join(mnesia:system_info(directory), Name))
    end,
    case Backup of
        ok ->
            try transaction(default, fun() ->
                case mnesia:read(?SCOPED_SCHEMAS, Instance, write) of
                    [{loom_scoped_schema, Instance, 1}] -> ok;
                    [] ->
                        Current = mnesia:match_object(?SCOPED_RECORDS,
                            {loom_scoped_record, {Instance, '_', '_'}, '_', '_'}, write),
                        lists:foreach(fun({loom_scoped_record, {Instance0, Table, Id}, Namespace, R}) ->
                            true = Namespace =:= {Instance0, Table},
                            Updated = loom_store_legacy:record(element(1, R), R),
                            ok = valid_scoped_record(Table, Updated),
                            true = element(2, Updated) =:= Id,
                            mnesia:write(?SCOPED_RECORDS,
                                {loom_scoped_record, {Instance0, Table, Id}, Namespace, Updated}, write)
                        end, Current),
                        Previous = case mnesia:read(?SCOPED_COUNTERS, Instance, write) of
                            [] -> 0; [{loom_scoped_counter, Instance, Value}] -> Value
                        end,
                        Highest = lists:foldl(fun({loom_scoped_record, {_, _, Id}, _, _}, Acc) ->
                            max(Acc, allocated_id(Id)) end, Previous, Current),
                        mnesia:write(?SCOPED_COUNTERS, {loom_scoped_counter, Instance, Highest}, write),
                        mnesia:write(?SCOPED_SCHEMAS, {loom_scoped_schema, Instance, 1}, write);
                    [{loom_scoped_schema, Instance, Version}] -> {error, {unsupported_schema_version, Version}}
                end
            end) catch error:Reason -> {error, {schema_migration_failed, Reason}} end;
        {error, Reason} -> {error, {schema_backup_failed, Reason}}
    end.

%% Schema 2 prevents reopening indexed data with a schema-1 writer that does
%% not maintain the index. Hosts must quiesce the namespace during upgrade.
migrate_workflow_index(Instance) ->
    Rows = ?MODULE:list({?MODULE, Instance}, projects),
    Backup = case Rows of
        [] -> ok;
        _ -> mnesia:backup(filename:join(mnesia:system_info(directory),
            "loom-before-schema-2-" ++ integer_to_list(erlang:system_time(nanosecond)) ++ ".backup"))
    end,
    case Backup of
        ok ->
            try transaction(default, fun() ->
                case mnesia:read(?SCOPED_SCHEMAS, Instance, write) of
                    [{loom_scoped_schema, Instance, 1}] ->
                        mnesia:lock({table, ?WORKFLOW_INDEX}, write),
                        Old = mnesia:match_object(?WORKFLOW_INDEX,
                            {loom_workflow_index, {Instance, '_', '_', '_'}, '_'}, write),
                        [mnesia:delete(?WORKFLOW_INDEX, K, write) || {_, K, _} <- Old],
                        [update_workflow_index(Instance, undefined, R) || R <- ?MODULE:list({?MODULE, Instance}, projects)],
                        mnesia:write(?WORKFLOW_INDEX, {loom_workflow_index, {Instance, ready}, 2}, write),
                        mnesia:write(?SCOPED_SCHEMAS, {loom_scoped_schema, Instance, 2}, write), ok;
                    [{loom_scoped_schema, Instance, 2}] -> ok;
                    _ -> {error, schema_changed}
                end
            end) catch error:Reason -> {error, {schema_migration_failed, Reason}} end;
        {error, Reason} -> {error, {schema_backup_failed, Reason}}
    end.


%% Schema 3 prevents older writers from silently omitting execution ownership
%% keys. Administrative upgrades require quiescent writers and full backups.
migrate_execution_index(Instance) ->
    Store = {?MODULE, Instance},
    Nonempty = ?MODULE:list(Store, executions) =/= [] orelse ?MODULE:list(Store, projects) =/= [],
    Backup = case Nonempty of
        false -> ok;
        true -> mnesia:backup(filename:join(mnesia:system_info(directory),
            "loom-before-schema-3-" ++ integer_to_list(erlang:system_time(nanosecond)) ++ ".backup"))
    end,
    case Backup of
        ok ->
            try transaction(default, fun() ->
                case mnesia:read(?SCOPED_SCHEMAS, Instance, write) of
                    [{loom_scoped_schema, Instance, 2}] ->
                        mnesia:lock({table, ?EXECUTION_INDEX}, write),
                        Old = mnesia:match_object(?EXECUTION_INDEX,
                            {loom_execution_index, {Instance, '_', '_'}, '_'}, write),
                        [mnesia:delete(?EXECUTION_INDEX, K, write) || {_, K, _} <- Old],
                        [update_execution_index(Instance, undefined, R) || R <- ?MODULE:list(Store, executions)],
                        mnesia:write(?EXECUTION_INDEX, {loom_execution_index, {Instance, ready}, 3}, write),
                        mnesia:write(?SCOPED_SCHEMAS, {loom_scoped_schema, Instance, 3}, write), ok;
                    [{loom_scoped_schema, Instance, 3}] -> ok;
                    _ -> {error, schema_changed}
                end
            end) catch error:Reason -> {error, {schema_migration_failed, Reason}} end;
        {error, Reason} -> {error, {schema_backup_failed, Reason}}
    end.


%% Schema 4 adds raw status/finish keys, including unknown-time coverage.
migrate_finish_index(Instance) ->
    Store = {?MODULE, Instance},
    Nonempty = ?MODULE:list(Store, executions) =/= [] orelse ?MODULE:list(Store, projects) =/= [],
    Backup = case Nonempty of
        false -> ok;
        true -> mnesia:backup(filename:join(mnesia:system_info(directory),
            "loom-before-schema-4-" ++ integer_to_list(erlang:system_time(nanosecond)) ++ ".backup"))
    end,
    case Backup of
        ok ->
            try transaction(default, fun() ->
                case mnesia:read(?SCOPED_SCHEMAS, Instance, write) of
                    [{loom_scoped_schema, Instance, 3}] ->
                        mnesia:lock({table, ?FINISH_INDEX}, write),
                        Old = mnesia:match_object(?FINISH_INDEX,
                            {loom_finish_index, {Instance, '_', '_', '_', '_'}, '_'}, write),
                        [mnesia:delete(?FINISH_INDEX, K, write) || {_, K, _} <- Old],
                        [update_finish_index(Instance, undefined, R) || R <- ?MODULE:list(Store, projects)],
                        mnesia:write(?FINISH_INDEX, {loom_finish_index, {Instance, ready}, 4}, write),
                        mnesia:write(?SCOPED_SCHEMAS, {loom_scoped_schema, Instance, 4}, write), ok;
                    [{loom_scoped_schema, Instance, 4}] -> ok;
                    _ -> {error, schema_changed}
                end
            end) catch error:Reason -> {error, {schema_migration_failed, Reason}} end;
        {error, Reason} -> {error, {schema_backup_failed, Reason}}
    end.


%% Older binaries must not bypass limits, omit schedules, or ignore corrected reports.
%% Quiesce the instance before upgrade; retain a backup before changing its marker.
migrate_capacity_controls(Instance, From, To) ->
    Rows = transaction(default, fun() ->
        mnesia:match_object(?SCOPED_RECORDS, {loom_scoped_record, {Instance, '_', '_'}, '_', '_'}, read)
    end),
    Backup = case Rows of
        [] -> ok;
        _ -> mnesia:backup(filename:join(mnesia:system_info(directory),
            "loom-before-schema-" ++ integer_to_list(To) ++ "-" ++ integer_to_list(erlang:system_time(nanosecond)) ++ ".backup"))
    end,
    case Backup of
        ok -> transaction(default, fun() ->
            case mnesia:read(?SCOPED_SCHEMAS, Instance, write) of
                [{loom_scoped_schema, Instance, From}] ->
                    mnesia:write(?SCOPED_SCHEMAS, {loom_scoped_schema, Instance, To}, write), ok;
                [{loom_scoped_schema, Instance, To}] -> ok;
                _ -> {error, schema_changed}
            end
        end);
        {error, Reason} -> {error, {schema_backup_failed, Reason}}
    end.


allocated_id(Id) when is_integer(Id), Id >= 0 -> Id;
allocated_id(Id) when is_binary(Id) ->
    %% Only store-generated execution IDs share this counter with events.
    case Id of
        <<"execution-", Number/binary>> -> try binary_to_integer(Number) catch error:badarg -> 0 end;
        _ -> 0
    end;
allocated_id(_) -> 0.

scoped_table(Table, RecordName, Attributes, Extra) ->
    Type = proplists:get_value(type, Extra, set),
    case mnesia:create_table(Table, [{disc_copies, [node()]}, {type, Type},
        {record_name, RecordName}, {attributes, Attributes} | proplists:delete(type, Extra)]) of
        {atomic, ok} -> ok;
        {aborted, {already_exists, Table}} ->
            %% Fail on incompatible existing data instead of interpreting it
            %% with new defaults. Value migrations do not alter physical layouts.
            case mnesia:wait_for_tables([Table], 10000) of
                ok ->
                    Valid = mnesia:table_info(Table, record_name) =:= RecordName andalso
                        mnesia:table_info(Table, attributes) =:= Attributes andalso
                        mnesia:table_info(Table, type) =:= Type andalso
                        lists:member(node(), mnesia:table_info(Table, disc_copies)) andalso
                        (Table =/= ?SCOPED_RECORDS orelse lists:member(3, mnesia:table_info(Table, index))),
                    case Valid of true -> ok; false -> {error, {incompatible_table, Table}} end;
                Error -> Error
            end;
        {aborted, Reason} -> {error, Reason}
    end.

put({?MODULE, Instance}, Table, Record) ->
    ok = ensure_writable(),
    ok = valid_scoped_record(Table, Record),
    transaction(default, fun() ->
        Key = {Instance, Table, element(2, Record)},
        case Table of
            projects ->
                Previous = case mnesia:read(?SCOPED_RECORDS, Key, write) of
                    [] -> undefined;
                    [{_, _, _, Old}] -> loom_store_legacy:record(project, Old)
                end,
                update_workflow_index(Instance, Previous, Record), update_finish_index(Instance, Previous, Record);
            executions ->
                Previous = case mnesia:read(?SCOPED_RECORDS, Key, write) of
                    [] -> undefined;
                    [{_, _, _, Old}] -> loom_store_legacy:record(execution, Old)
                end,
                update_execution_index(Instance, Previous, Record);
            _ -> ok
        end,
        mnesia:write(?SCOPED_RECORDS, {loom_scoped_record, Key, {Instance, Table}, Record}, write)
    end).

get({?MODULE, Instance}, Table, Key) ->
    ok = valid_scoped_table(Table),
    case read(?SCOPED_RECORDS, {Instance, Table, Key}) of
        [{loom_scoped_record, _, _, Record}] -> {ok, loom_store_legacy:record(element(1, Record), Record)};
        [] -> {error, not_found}
    end.

list({?MODULE, Instance}, Table) ->
    ok = valid_scoped_table(Table),
    transaction(default, fun() ->
        [loom_store_legacy:record(element(1, Record), Record) || {loom_scoped_record, _, _, Record} <-
            mnesia:index_read(?SCOPED_RECORDS, {Instance, Table}, namespace)]
    end).

delete({?MODULE, Instance}, Table, Key) ->
    ok = ensure_writable(),
    ok = valid_scoped_table(Table),
    transaction(default, fun() ->
        case {Table, mnesia:read(?SCOPED_RECORDS, {Instance, Table, Key}, write)} of
            {projects, [{_, _, _, Old}]} ->
                update_workflow_index(Instance, loom_store_legacy:record(project, Old), undefined),
                update_finish_index(Instance, loom_store_legacy:record(project, Old), undefined);
            {executions, [{_, _, _, Old}]} -> update_execution_index(Instance, loom_store_legacy:record(execution, Old), undefined);
            _ -> ok
        end,
        mnesia:delete(?SCOPED_RECORDS, {Instance, Table, Key}, write)
    end).

update_workflow_index(Instance, Old, New) ->
    Before = loom_store_workflow_index:key(Old), After = loom_store_workflow_index:key(New),
    case Before =:= After of
        true -> ok;
        false ->
            case Before of undefined -> ok; {S0, C0, I0} -> mnesia:delete(?WORKFLOW_INDEX, {Instance, S0, C0, I0}, write) end,
            case After of undefined -> ok; {S1, C1, I1} -> mnesia:write(?WORKFLOW_INDEX,
                {loom_workflow_index, {Instance, S1, C1, I1}, I1}, write) end
    end.

update_execution_index(Instance, Old, New) ->
    Before = loom_store_execution_index:key(Old), After = loom_store_execution_index:key(New),
    case Before =:= After of
        true -> ok;
        false ->
            case Before of undefined -> ok; {P0, I0} -> mnesia:delete(?EXECUTION_INDEX, {Instance, P0, I0}, write) end,
            case After of undefined -> ok; {P1, I1} -> mnesia:write(?EXECUTION_INDEX,
                {loom_execution_index, {Instance, P1, I1}, I1}, write) end
    end.

workflow_executions({?MODULE, Instance}, Ids, Limit) ->
    transaction(default, fun() ->
        %% Bulk snapshots avoid thousands of individual lock-server requests.
        %% The shared table lock protects records for the transaction lifetime.
        mnesia:lock({table, ?SCOPED_RECORDS}, read),
        mnesia:lock({table, ?EXECUTION_INDEX}, read),
        %% Gather keys before reading records, as for the creation index.
        case execution_groups(Instance, Ids, Limit, []) of
            {ok, Keys} -> {ok, [case mnesia:read(?SCOPED_RECORDS, {Instance, executions, Id}, read) of
                [{_, _, _, R}] ->
                    E = loom_store_legacy:record(execution, R),
                    true = E#execution.project_id =:= Project, E;
                [] -> error(incomplete_execution_index)
            end || {Project, Id} <- Keys]};
            Error -> Error
        end
    end).
execution_groups(_, [], _, Acc) -> {ok, lists:reverse(Acc)};
execution_groups(Instance, [Project | Rest], Limit, Acc) ->
    execution_next(Instance, Project, {Instance, Project, 0}, Rest, Limit, Acc).
execution_next(Instance, Project, Key, Rest, Limit, Acc) ->
    case mnesia:next(?EXECUTION_INDEX, Key) of
        {Instance, Project, Id} = Next ->
            case Limit of
                0 -> {error, query_limit_exceeded};
                _ -> execution_next(Instance, Project, Next, Rest, Limit - 1, [{Project, Id} | Acc])
            end;
        _ -> execution_groups(Instance, Rest, Limit, Acc)
    end.

update_finish_index(Instance, Old, New) ->
    Before = loom_store_finish_index:key(Old), After = loom_store_finish_index:key(New),
    case Before =:= After of
        true -> ok;
        false ->
            case Before of undefined -> ok; {S0, St0, T0, I0} ->
                mnesia:delete(?FINISH_INDEX, {Instance, S0, St0, T0, I0}, write) end,
            case After of undefined -> ok; {S1, St1, T1, I1} -> mnesia:write(?FINISH_INDEX,
                {loom_finish_index, {Instance, S1, St1, T1, I1}, I1}, write) end
    end.

workflow_finishes({?MODULE, Instance}, Scope, Statuses, From, Before, Limit) ->
    transaction(default, fun() ->
        %% Bulk snapshots avoid thousands of individual lock-server requests.
        %% The shared table lock protects records for the transaction lifetime.
        mnesia:lock({table, ?SCOPED_RECORDS}, read),
        mnesia:lock({table, ?FINISH_INDEX}, read),
        Next = fun({S, St, T, Id}) ->
            case mnesia:next(?FINISH_INDEX, {Instance, S, St, T, Id}) of
                {Instance, S1, St1, T1, I1} -> {S1, St1, T1, I1};
                _ -> '$end_of_table'
            end
        end,
        %% Complete key traversal before record reads grow transaction state.
        case loom_store_finish_index:keys(Next, Scope, Statuses, From, Before, Limit) of
            {ok, Keys} -> {ok, [case mnesia:read(?SCOPED_RECORDS, {Instance, projects, Id}, read) of
                [{_, _, _, Raw}] ->
                    R = loom_store_legacy:record(project, Raw),
                    Key = loom_store_finish_index:key(R), R;
                [] -> error(incomplete_finish_index)
            end || Key = {_, _, _, Id} <- Keys]};
            Error -> Error
        end
    end).

workflow_range({?MODULE, Instance}, Scope, From, Before, Limit) ->
    transaction(default, fun() ->
        %% Hold the index against inserts/deletes while fetching the cohort.
        %% Bulk snapshots avoid thousands of individual lock-server requests.
        %% The shared table lock protects records for the transaction lifetime.
        mnesia:lock({table, ?SCOPED_RECORDS}, read),
        mnesia:lock({table, ?WORKFLOW_INDEX}, read),
        %% Gather keys before reading records. Mnesia's prev compensates for
        %% transaction-local writes by scanning its transaction store; mixing
        %% record reads into traversal makes that bookkeeping grow each step.
        case range_prev(Instance, Scope, From, {Instance, Scope, Before, <<>>}, Limit, []) of
            {ok, Ids} -> {ok, [case mnesia:read(?SCOPED_RECORDS, {Instance, projects, Id}, read) of
                [{_, _, _, R}] -> loom_store_legacy:record(project, R);
                [] -> error(incomplete_workflow_index)
            end || Id <- Ids]};
            Error -> Error
        end
    end).
range_prev(Instance, Scope, From, Key, Limit, Acc) ->
    case mnesia:prev(?WORKFLOW_INDEX, Key) of
        {Instance, Scope, Created, Id} = Next when Created >= From ->
            case Limit of
                0 -> {error, query_limit_exceeded};
                _ -> range_prev(Instance, Scope, From, Next, Limit - 1, [Id | Acc])
            end;
        _ -> {ok, lists:reverse(Acc)}
    end.

append_event(Handle, Event) -> put(Handle, events, Event).
list_events({?MODULE, Instance}, ProjectId) ->
    transaction(default, fun() ->
        %% Filter in the table engine before copying payloads into the caller.
        %% Leaving namespace unbound avoids index_read materializing every event
        %% in the instance first. Transactional select includes staged writes.
        Pattern = {loom_scoped_record, '_', '$1', #event{project_id = '$2', _ = '_'}},
        Guards = [{'=:=', '$1', {const, {Instance, events}}},
            {'=:=', '$2', {const, ProjectId}}],
        Events = mnesia:select(?SCOPED_RECORDS, [{Pattern, Guards, [{element, 4, '$_'}]}], read),
        lists:keysort(#event.id, Events)
    end).
next_id(Handle, Prefix) ->
    iolist_to_binary(io_lib:format("~s-~b", [Prefix, next_event_id(Handle)])).
next_event_id({?MODULE, Instance}) ->
    counter(?SCOPED_COUNTERS, Instance, loom_scoped_counter).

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
    {notifications, notification, record_info(fields, notification)},
    {executions, execution, record_info(fields, execution)},
    {cost_ledger, cost_ledger_entry, record_info(fields, cost_ledger_entry)},
    {activity, activity, record_info(fields, activity)},
    {bulk_commands, bulk_command, record_info(fields, bulk_command)},
    {capacity_controls, capacity_control, record_info(fields, capacity_control)},
    {workflow_schedules, workflow_schedule, record_info(fields, workflow_schedule)},
    {schedule_commands, schedule_command, record_info(fields, schedule_command)},
    {schedule_occurrences, schedule_occurrence, record_info(fields, schedule_occurrence)},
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
    list_to_atom("loom_engine_" ++ atom_to_list(LogicalName)).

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
%% loom_store_ets — but that counter resets on every VM restart, which is
%% fatal here: next_event_id/0's value orders events (list_events/1 sorts by
%% it), so a reset would sort new events before old ones, and a reused
%% integer would silently overwrite an old record in a `set` table. Counter
%% updates participate in the transaction containing their associated writes.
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
    counter(?COUNTERS_TABLE, ?COUNTER_KEY, ?COUNTERS_TABLE).

put(Table, Record) ->
    ok = write(mnesia_table(Table), Record).

get(Table, Key) ->
    case read(mnesia_table(Table), Key) of
        [Record] -> {ok, Record};
        [] -> {error, not_found}
    end.

list(Table) ->
    MnesiaTable = mnesia_table(Table),
    transaction(default, fun() -> mnesia:match_object(MnesiaTable, mnesia:table_info(MnesiaTable, wild_pattern), read) end).

delete(Table, Key) ->
    ok = remove(mnesia_table(Table), Key).

append_event(Event) ->
    ok = write(mnesia_table(?EVENTS_TABLE), Event).

list_events(ProjectId) ->
    MnesiaTable = mnesia_table(?EVENTS_TABLE),
    All = transaction(default, fun() -> mnesia:match_object(MnesiaTable, mnesia:table_info(MnesiaTable, wild_pattern), read) end),
    Filtered = [E || E <- All, E#event.project_id =:= ProjectId],
    lists:sort(fun(A, B) -> A#event.id =< B#event.id end, Filtered).

next_id(Prefix) ->
    N = next_counter(),
    iolist_to_binary(io_lib:format("~s-~b", [Prefix, N])).

next_event_id() ->
    next_counter().
