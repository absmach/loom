%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Ephemeral storage. Legacy calls retain named tables for standalone tests;
%% explicit handles use unnamed tables owned by the calling instance supervisor.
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

-export([workflow_range/5, workflow_query_page/5, workflow_executions/3, workflow_finishes/6]).
-export([open/0, put/3, get/3, list/2, delete/3, append_event/2, list_events/2, next_id/2, next_event_id/1]).

-export([transaction/2, read_transaction/2, capabilities/0]).

%% ETS keeps its existing instance transaction lock and ephemeral semantics.
read_transaction(Handle, Fun) -> transaction(Handle, Fun).

-define(TABLES, [projects, tasks, notifications, executions, cost_ledger, activity, bulk_commands, capacity_controls, workflow_schedules, schedule_commands, schedule_occurrences, usage_calls, resource_leases, lease_commands, lifecycle, journal_entries, stream_entries, memory_entries]).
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

put(Table, Record) -> put(default, Table, Record).
get(Table, Key) -> get(default, Table, Key).
list(Table) -> list(default, Table).
delete(Table, Key) -> delete(default, Table, Key).
append_event(Event) -> ?MODULE:put(events, Event).
list_events(ProjectId) -> list_events(default, ProjectId).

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
    Counter = ets:new(loom_instance_counter, [public, set, {keypos, 2}]),
    Index = ets:new(loom_workflow_index, [public, ordered_set, {keypos, 2}]),
    Executions = ets:new(loom_execution_index, [public, ordered_set, {keypos, 2}]),
    Finishes = ets:new(loom_finish_index, [public, ordered_set, {keypos, 2}]),
    {ok, {?MODULE, Tables#{counter => Counter, workflow_index => Index, execution_index => Executions, finish_index => Finishes}}}.

%% Serialize readers and writers, staging writes until the callback succeeds.
%% This gives rollback for ordinary errors, not durability or crash recovery.
capabilities() -> #{conditional_commit => true, durable => false,
    acknowledgement => memory, schema_version => 1}.

transaction(Handle, Fun) ->
    Key = {?MODULE, Handle},
    case erlang:get(Key) of
        undefined ->
            locked({Key, self()}, fun() ->
                erlang:put(Key, #{}),
                try
                    Result = Fun(),
                    maps:foreach(fun({Table, Id}, Value) ->
                        case Value of
                            deleted -> ets:delete(table(Handle, Table), Id);
                            {record, Record} -> ets:insert(table(Handle, Table), Record)
                        end
                    end, erlang:get(Key)),
                    Result
                after erlang:erase(Key) end
            end);
        _ -> Fun()
    end.

%% global's distributed retry backoff can delay a tiny local read by hundreds
%% of milliseconds. These handles are node-local; retry briefly while yielding.
locked(Lock, Fun) ->
    case global:set_lock(Lock, [node()], 0) of
        true -> try Fun() after global:del_lock(Lock, [node()]) end;
        false -> receive after 1 -> locked(Lock, Fun) end
    end.

put(Handle, Table, Record) ->
    transaction(Handle, fun() ->
        %% Validate before publishing any member of a batch.
        true = ets:info(table(Handle, Table), keypos) =:= 2,
        true = is_tuple(Record) andalso tuple_size(Record) >= 2,
        case {Handle, Table} of
            {{?MODULE, _}, projects} ->
                Old = case get(Handle, projects, element(2, Record)) of {ok, R} -> R; _ -> undefined end,
                update_workflow_index(Handle, Old, Record), update_finish_index(Handle, Old, Record);
            {{?MODULE, _}, executions} ->
                Old = case get(Handle, executions, element(2, Record)) of {ok, R} -> R; _ -> undefined end,
                update_execution_index(Handle, Old, Record);
            _ -> ok
        end,
        stage(Handle, Table, element(2, Record), {record, Record}), ok
    end).
get(Handle, Table, Id) ->
    transaction(Handle, fun() ->
        case maps:get({Table, Id}, erlang:get({?MODULE, Handle}), unstaged) of
            deleted -> {error, not_found};
            {record, Record} -> {ok, Record};
            unstaged -> case ets:lookup(table(Handle, Table), Id) of
                [Record] -> {ok, Record}; [] -> {error, not_found}
            end
        end
    end).
list(Handle, Table) ->
    transaction(Handle, fun() ->
        Base = maps:from_list([{element(2, R), R} || R <- ets:tab2list(table(Handle, Table))]),
        maps:values(maps:fold(fun
            ({T, Id}, deleted, Acc) when T =:= Table -> maps:remove(Id, Acc);
            ({T, Id}, {record, R}, Acc) when T =:= Table -> Acc#{Id => R};
            (_, _, Acc) -> Acc
        end, Base, erlang:get({?MODULE, Handle})))
    end).
delete(Handle, Table, Id) ->
    transaction(Handle, fun() ->
        _ = table(Handle, Table),
        case {Handle, Table, get(Handle, Table, Id)} of
            {{?MODULE, _}, projects, {ok, Old}} ->
                update_workflow_index(Handle, Old, undefined), update_finish_index(Handle, Old, undefined);
            {{?MODULE, _}, executions, {ok, Old}} -> update_execution_index(Handle, Old, undefined);
            _ -> ok
        end,
        stage(Handle, Table, Id, deleted), ok
    end).
update_workflow_index(Handle, Old, New) ->
    Before = loom_store_workflow_index:key(Old), After = loom_store_workflow_index:key(New),
    case Before =:= After of
        true -> ok;
        false ->
            case Before of undefined -> ok; _ -> stage(Handle, workflow_index, Before, deleted) end,
            case After of undefined -> ok; _ -> stage(Handle, workflow_index, After, {record, {workflow_index, After}}) end
    end.

update_execution_index(Handle, Old, New) ->
    Before = loom_store_execution_index:key(Old), After = loom_store_execution_index:key(New),
    case Before =:= After of
        true -> ok;
        false ->
            case Before of undefined -> ok; _ -> stage(Handle, execution_index, Before, deleted) end,
            case After of undefined -> ok; _ -> stage(Handle, execution_index, After, {record, {execution_index, After}}) end
    end.

workflow_executions(Handle, Ids, Limit) ->
    transaction(Handle, fun() ->
        0 = map_size(erlang:get({?MODULE, Handle})),
        execution_groups(Handle, Ids, Limit, [])
    end).
execution_groups(_, [], _, Acc) -> {ok, lists:reverse(Acc)};
execution_groups(Handle, [Project | Rest], Limit, Acc) ->
    execution_next(Handle, Project, {Project, 0}, Rest, Limit, Acc).
execution_next(Handle, Project, Key, Rest, Limit, Acc) ->
    case ets:next(table(Handle, execution_index), Key) of
        {Project, Id} = Next ->
            case Limit of
                0 -> {error, query_limit_exceeded};
                _ ->
                    [R = #execution{project_id = Project}] = ets:lookup(table(Handle, executions), Id),
                    execution_next(Handle, Project, Next, Rest, Limit - 1, [R | Acc])
            end;
        _ -> execution_groups(Handle, Rest, Limit, Acc)
    end.

update_finish_index(Handle, Old, New) ->
    Before = loom_store_finish_index:key(Old), After = loom_store_finish_index:key(New),
    case Before =:= After of
        true -> ok;
        false ->
            case Before of undefined -> ok; _ -> stage(Handle, finish_index, Before, deleted) end,
            case After of undefined -> ok; _ -> stage(Handle, finish_index, After, {record, {finish_index, After}}) end
    end.

workflow_finishes(Handle, Scope, Statuses, From, Before, Limit) ->
    transaction(Handle, fun() ->
        0 = map_size(erlang:get({?MODULE, Handle})),
        Next = fun(Key) -> ets:next(table(Handle, finish_index), Key) end,
        case loom_store_finish_index:keys(Next, Scope, Statuses, From, Before, Limit) of
            {ok, Keys} -> {ok, [begin
                [R] = ets:lookup(table(Handle, projects), Id),
                Key = loom_store_finish_index:key(R), R
            end || Key = {_, _, _, Id} <- Keys]};
            Error -> Error
        end
    end).

workflow_range(Handle, Scope, From, Before, Limit) ->
    transaction(Handle, fun() ->
        %% Collection reads are read-only; staged writes have not reached ETS.
        0 = map_size(erlang:get({?MODULE, Handle})),
        range_prev(Handle, Scope, From, {Scope, Before, <<>>}, Limit, [])
    end).
workflow_query_page(Handle, Scope, From, {At, Id}, Limit) ->
    transaction(Handle, fun() -> {ok, page_prev(Handle, Scope, From, {Scope, At, Id}, Limit)} end).
page_prev(_, _, _, _, 0) -> [];
page_prev(Handle, Scope, From, Key, Limit) ->
    case ets:prev(table(Handle, workflow_index), Key) of
        {Scope, Created, Id} = Next when Created >= From ->
            [R] = ets:lookup(table(Handle, projects), Id),
            [R | page_prev(Handle, Scope, From, Next, Limit - 1)];
        _ -> []
    end.
range_prev(Handle, Scope, From, Key, Limit, Acc) ->
    case ets:prev(table(Handle, workflow_index), Key) of
        {Scope, Created, Id} = Next when Created >= From ->
            case Limit of
                0 -> {error, query_limit_exceeded};
                _ ->
                    [R] = ets:lookup(table(Handle, projects), Id),
                    range_prev(Handle, Scope, From, Next, Limit - 1, [R | Acc])
            end;
        _ -> {ok, lists:reverse(Acc)}
    end.

stage(Handle, Table, Id, Value) ->
    Key = {?MODULE, Handle}, erlang:put(Key, (erlang:get(Key))#{{Table, Id} => Value}).
append_event(Handle, Event) -> put(Handle, events, Event).
list_events(Handle, ProjectId) ->
    lists:sort(fun(A, B) -> A#event.id < B#event.id end,
        [E || E <- list(Handle, events), E#event.project_id =:= ProjectId]).
next_id(Handle, Prefix) ->
    iolist_to_binary(io_lib:format("~s-~b", [Prefix, next_event_id(Handle)])).
next_event_id(default) -> next_event_id();
next_event_id(Handle) ->
    transaction(Handle, fun() ->
        N = case get(Handle, counter, sequence) of
            {error, not_found} -> 1; {ok, {counter, sequence, Value}} -> Value + 1
        end,
        put(Handle, counter, {counter, sequence, N}), N
    end).
table(default, Name) -> Name;
table({?MODULE, Tables}, Name) -> maps:get(Name, Tables).
