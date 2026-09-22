%% Offline host administration, not a workflow command. Source tables are never
%% modified. The host must quiesce all source and destination writers.
-module(loom_store_import).
-export([snapshot/0, digest/1, target/2, commit/4]).
-define(RECEIPTS, loom_import_receipts).
-define(MAX_ROWS, 10000).
-define(MAX_BYTES, 67108864).

snapshot() ->
    case mnesia:is_transaction() of
        true -> read_snapshot();
        false -> tx(fun read_snapshot/0)
    end.

read_snapshot() ->
    Tables = lists:sort([T || T <- mnesia:system_info(tables),
        lists:prefix("loom_engine_", atom_to_list(T)) orelse T =:= loom_mnesia_counters]),
    Required = [loom_engine_projects, loom_engine_tasks, loom_engine_executions,
        loom_engine_events, loom_engine_notifications, loom_engine_cost_ledger, loom_mnesia_counters],
    require(lists:all(fun(T) -> lists:member(T, Tables) end, Required), incomplete_source),
    require(mnesia:wait_for_tables(Tables, 10000) =:= ok, source_unavailable),
    lists:foreach(fun(T) -> mnesia:lock({table, T}, read) end, Tables),
    require(lists:sum([mnesia:table_info(T, size) || T <- Tables]) =< ?MAX_ROWS, import_too_large),
    {Rows, _} = lists:mapfoldl(fun(T, Bytes) ->
        require(mnesia:table_info(T, type) =:= set andalso
            lists:member(node(), mnesia:table_info(T, disc_copies)), incompatible_source_table),
        {Values, Size} = mnesia:foldl(fun(R, {Acc, N}) ->
            Next = N + erlang:external_size(R),
            require(Next =< ?MAX_BYTES, import_too_large), {[R | Acc], Next}
        end, {[], Bytes}, T),
        {{T, mnesia:table_info(T, record_name), mnesia:table_info(T, attributes), lists:sort(Values)}, Size}
    end, 0, Tables),
    Rows.

digest(Snapshot) -> binary:encode_hex(crypto:hash(sha256,
    term_to_binary({loom_standalone_import_v1, Snapshot}, [deterministic])), lowercase).

target(Instance, Digest) -> tx(fun() -> target_tx(Instance, Digest) end).
target_tx(Instance, Digest) ->
    Tables = mnesia:system_info(tables),
    Receipt = case lists:member(?RECEIPTS, Tables) of
        false -> [];
        true ->
            receipt_layout(),
            mnesia:read(?RECEIPTS, Instance, write)
    end,
    case Receipt of
        [{loom_import_receipt, Instance, Digest, Reply}] ->
            Required = [loom_scoped_records, loom_scoped_counters, loom_scoped_schemas],
            require(lists:all(fun(T) -> lists:member(T, Tables) end, Required), incomplete_target),
            require(mnesia:wait_for_tables(Required, 10000) =:= ok, target_unavailable),
            case mnesia:read(loom_scoped_schemas, Instance, read) of
                [{loom_scoped_schema, Instance, 1}] -> ok; % Original receipt survives a pre-index restore.
                [{loom_scoped_schema, Instance, Version}] when Version =:= 2; Version =:= 3; Version =:= 4; Version =:= 5; Version =:= 6; Version =:= 7; Version =:= 8; Version =:= 9 ->
                    require(lists:member(loom_workflow_index, Tables), incomplete_target),
                    require(mnesia:wait_for_tables([loom_workflow_index], 10000) =:= ok, target_unavailable),
                    require(mnesia:read(loom_workflow_index, {Instance, ready}, read) =:=
                        [{loom_workflow_index, {Instance, ready}, 2}], incomplete_target),
                    case Version of
                        2 -> ok;
                        _ ->
                            require(lists:member(loom_execution_index, Tables), incomplete_target),
                            require(mnesia:wait_for_tables([loom_execution_index], 10000) =:= ok, target_unavailable),
                            require(mnesia:read(loom_execution_index, {Instance, ready}, read) =:=
                                [{loom_execution_index, {Instance, ready}, 3}], incomplete_target)
                    end,
                    case Version of
                        V when V >= 4 ->
                            require(lists:member(loom_finish_index, Tables), incomplete_target),
                            require(mnesia:wait_for_tables([loom_finish_index], 10000) =:= ok, target_unavailable),
                            require(mnesia:read(loom_finish_index, {Instance, ready}, read) =:=
                                [{loom_finish_index, {Instance, ready}, 4}], incomplete_target);
                        _ -> ok
                    end;
                _ -> throw({import_error, unsupported_target_schema})
            end,
            case mnesia:read(loom_scoped_counters, Instance, read) of
                [{loom_scoped_counter, Instance, N}] ->
                    require(is_integer(N) andalso N >= maps:get(counter_floor, Reply), incomplete_target);
                _ -> throw({import_error, incomplete_target})
            end,
            {replay, Reply};
        [_] -> throw({import_error, import_conflict});
        [] ->
            lists:foreach(fun(T) ->
                case lists:member(T, Tables) of
                    false -> ok;
                    true ->
                        require(mnesia:wait_for_tables([T], 10000) =:= ok, target_unavailable),
                        mnesia:lock({table, T}, write),
                        case T of
                            loom_scoped_records ->
                                require(mnesia:match_object(T, {loom_scoped_record,
                                    {Instance, '_', '_'}, '_', '_'}, read) =:= [], target_not_empty);
                            loom_scoped_counters ->
                                C = mnesia:read(T, Instance, read),
                                require(C =:= [] orelse C =:= [{loom_scoped_counter, Instance, 0}], target_not_empty);
                            loom_scoped_schemas ->
                                V = mnesia:read(T, Instance, read),
                                require(V =:= [] orelse V =:= [{loom_scoped_schema, Instance, 1}] orelse V =:= [{loom_scoped_schema, Instance, 2}] orelse V =:= [{loom_scoped_schema, Instance, 3}] orelse V =:= [{loom_scoped_schema, Instance, 4}] orelse V =:= [{loom_scoped_schema, Instance, 5}] orelse V =:= [{loom_scoped_schema, Instance, 6}] orelse V =:= [{loom_scoped_schema, Instance, 7}] orelse V =:= [{loom_scoped_schema, Instance, 8}] orelse V =:= [{loom_scoped_schema, Instance, 9}], unsupported_target_schema)
                        end
                end
            end, [loom_scoped_schemas, loom_scoped_records, loom_scoped_counters]),
            fresh
    end.

commit(Instance, Snapshot, Rows, Summary) ->
    Digest = maps:get(digest, Summary),
    case target(Instance, Digest) of
        {replay, Reply} -> {ok, Reply};
        fresh ->
            Name = "loom-before-standalone-import-" ++ integer_to_list(erlang:system_time(nanosecond)) ++ ".backup",
            Backup = filename:join(mnesia:system_info(directory), Name),
            require(mnesia:backup(Backup) =:= ok, backup_failed),
            case loom_store:open(Instance) of
                {ok, Store} ->
                    ensure_receipts(),
                    Reply = Summary#{backup_path => list_to_binary(Backup), imported_at_unix_ms => erlang:system_time(millisecond)},
                    tx(fun() ->
                        require(read_snapshot() =:= Snapshot, source_changed),
                        case target_tx(Instance, Digest) of
                            {replay, Previous} -> {ok, Previous};
                            fresh ->
                                lists:foreach(fun({Table, R}) -> ok = loom_store:put(Store, Table, R) end, Rows),
                                mnesia:write(loom_scoped_counters, {loom_scoped_counter, Instance,
                                    maps:get(counter_floor, Summary)}, write),
                                mnesia:write(?RECEIPTS, {loom_import_receipt, Instance, Digest, Reply}, write),
                                {ok, Reply}
                        end
                    end);
                {error, _} -> throw({import_error, target_unavailable})
            end
    end.

ensure_receipts() ->
    case mnesia:create_table(?RECEIPTS, [{disc_copies, [node()]}, {type, set},
        {record_name, loom_import_receipt}, {attributes, [instance_id, digest, receipt]}]) of
        {atomic, ok} -> ok;
        {aborted, {already_exists, ?RECEIPTS}} -> ok;
        _ -> throw({import_error, receipt_store_unavailable})
    end,
    receipt_layout().

receipt_layout() ->
    require(mnesia:wait_for_tables([?RECEIPTS], 10000) =:= ok, receipt_store_unavailable),
    require(mnesia:table_info(?RECEIPTS, record_name) =:= loom_import_receipt andalso
        mnesia:table_info(?RECEIPTS, attributes) =:= [instance_id, digest, receipt] andalso
        mnesia:table_info(?RECEIPTS, type) =:= set andalso
        lists:member(node(), mnesia:table_info(?RECEIPTS, disc_copies)), incompatible_receipt_store).

tx(Fun) ->
    case mnesia:sync_transaction(Fun) of
        {atomic, Result} -> ok = mnesia:sync_log(), Result;
        {aborted, {throw, {import_error, Reason}}} -> throw({import_error, Reason});
        {aborted, _} -> throw({import_error, import_transaction_failed})
    end.
require(true, _) -> ok;
require(false, Reason) -> throw({import_error, Reason}).
