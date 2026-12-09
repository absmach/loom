%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Native Events and Query API. Reads recheck current host authority.
-module(loom_query).
-include_lib("loom_store/include/loom_store.hrl").
-export([event_feed/3, scheduled_runs/3]).
-export([schedule/3, schedules/3, schedule_history/3, schedule_result/3]).
-export([resources/3, sessions/3, attention/3, measurements/3, attempts/3, spans/3, child_runs/3]).
-export([budget/3, budget_result/3, outstanding_capacity/3, outstanding_capacity_result/3, capacity/3, capacity_result/3, bulk_result/3, bulk_preview/3, get/3, attempt/3, activity/3, events/3, list/3, aggregate/3, history/3, executors/3, telemetry/3]).

schedule_call(Instance, Context, Query) -> loom_schedule:query(schedule_get, Instance, Context, Query).
schedules_call(Instance, Context, Query) -> loom_schedule:query(schedule_list, Instance, Context, Query).
schedule_history_call(Instance, Context, Query) -> loom_schedule:query(schedule_history, Instance, Context, Query).
schedule_result_call(Instance, Context, Query) -> loom_schedule:query(schedule_result, Instance, Context, Query).

budget_call(Instance, Context, Query) -> loom_capacity_control:call(budget_query, Instance, Context, Query).
budget_result_call(Instance, Context, Query) -> loom_capacity_control:call(budget_result, Instance, Context, Query).

outstanding_capacity_call(Instance, Context, Query) -> loom_capacity_control:call(outstanding_capacity_query, Instance, Context, Query).
outstanding_capacity_result_call(Instance, Context, Query) -> loom_capacity_control:call(outstanding_capacity_result, Instance, Context, Query).

capacity_call(Instance, Context, Query) -> loom_capacity_control:call(capacity_query, Instance, Context, Query).
capacity_result_call(Instance, Context, Query) -> loom_capacity_control:call(capacity_result, Instance, Context, Query).

bulk_result_call(Instance, Context, Query) -> loom_bulk:result(Instance, Context, Query).

telemetry_call(Instance, Context, Query) ->
    case loom_workflow:boundary(telemetry_query, Context, Query) of
        ok -> loom_telemetry:query(loom_instance:options(Instance), Context);
        Error -> Error
    end.

executors_call(Instance, Context, Query) ->
    case loom_workflow:boundary(executor_list, Context, Query) of
        ok ->
            Options = loom_instance:options(Instance),
            loom_telemetry:span(Options, executor_list, fun() -> loom_executor_view:query(Options, Context) end);
        Error -> Error
    end.

get_call(Instance, Context, Query) ->
    with_workflow(workflow_get, Instance, Context, Query, fun(Project, Options) ->
        bounded(loom_workflow:snapshot(Project, Options))
    end, fun
        ({ok, Run}, Options) -> bounded(Run#{parent_run => loom_child_runs:parent(
            Options, Context, maps:get(workflow_id, Query))});
        (Error, _) -> Error
    end).
attempts_call(Instance, Context, Query) ->
    with_workflow(attempt_list, Instance, Context, Query, fun(Project, Options) ->
        case loom_store:workflow_attempt_timings(loom_services:store(Options), [Project#project.id],
                maps:get(attempt_scan_limit, Query, 10000)) of
            {ok, Records} ->
                case loom_attempt_history:page(Project, Records, Query) of
                    {error, _} = Error -> Error;
                    Page -> bounded(Page)
                end;
            {error, Reason} -> loom_workflow:error_result(Reason)
        end
    end).
attempt_call(Instance, Context, Query) ->
    with_attempt(attempt_get, Instance, Context, Query, fun(E, Options) ->
        bounded((loom_workflow:attempt_evidence(E))#{usage_history => loom_usage_history:projection(E), measurements =>
            loom_measurements:projection(loom_services:store(Options), E#execution.id),
            attempt_report => loom_attempt_reports:projection(loom_services:store(Options), E#execution.id)})
    end).
measurements_call(Instance, Context, Query) ->
    with_workflow(measurement_query, Instance, Context, Query, fun(P, Options) ->
        bounded(loom_measurements:workflow(P, Options, Context, Query))
    end).
activity_call(Instance, Context, Query) ->
    with_attempt(activity_query, Instance, Context, Query, fun(E, Options) ->
        bounded((loom_activity:page(loom_services:store(Options), E#execution.id, Query))#{
            workflow_id => E#execution.project_id, step_id => maps:get(step_id, Query),
            capture_enabled => maps:get(activity, Options, undefined) =/= undefined})
    end).
spans_call(Instance, Context, Query) ->
    with_attempt(span_query, Instance, Context, Query, fun(E, Options) ->
        bounded((loom_spans:page(loom_services:store(Options), E#execution.id, Query))#{
            workflow_id => E#execution.project_id, step_id => maps:get(step_id, Query),
            capture_enabled => maps:get(activity, Options, undefined) =/= undefined})
    end).
child_runs_call(Instance, Context, Query) ->
    with_attempt(child_run_query, Instance, Context, Query, fun(E, Options) ->
        bounded((loom_child_runs:page(loom_services:store(Options), E#execution.id, Query))#{
            workflow_id => E#execution.project_id, step_id => maps:get(step_id, Query)})
    end, fun
        ({ok, Page}, Options) -> bounded(loom_child_runs:resolve(Options, Context, Page));
        (Error, _) -> Error
    end).
with_attempt(Type, Instance, Context, Query, Fun) ->
    with_attempt(Type, Instance, Context, Query, Fun, fun(Result, _) -> Result end).
with_attempt(Type, Instance, Context, Query, Fun, After) ->
    with_workflow(Type, Instance, Context, Query, fun(Project, Options) ->
        W = loom_workflow:metadata(Project),
        TaskId = maps:get(maps:get(step_id, Query), maps:get(task_ids, W), undefined),
        case loom_store:get(loom_services:store(Options), executions, maps:get(attempt_id, Query)) of
            {ok, E = #execution{project_id = ProjectId, task_id = TaskId}} when ProjectId =:= Project#project.id ->
                Fun(E, Options);
            _ -> loom_workflow:error_result(not_found)
        end
    end, After).
events_call(Instance, Context, Query) ->
    with_workflow(query, Instance, Context, Query, fun(Project, Options) ->
        W = loom_workflow:metadata(Project), After = maps:get(after_sequence, Query), Limit = maps:get(limit, Query),
        case loom_event_history:check_cursor(W, Project#project.id, After) of
            ok -> event_page(Project, Options, W, After, Limit, maps:get(types, Query, all));
            Error -> Error
        end
    end).
event_page(Project, Options, W, After, Limit, Types) ->
    Events = [#{schema_version => 1, instance_id => maps:get(instance_id, W),
        scope => maps:get(scope, maps:get(context, W)), workflow_id => Project#project.id,
        sequence => Revision, workflow_revision => Revision, type => atom_to_binary(E#event.type),
        at_unix_ms => E#event.at, data => Data}
        || E = #event{payload = #{workflow_revision := Revision, data := Data}} <-
            loom_store:list_events(loom_services:store(Options), Project#project.id), Revision > After,
            Types =:= all orelse lists:member(atom_to_binary(E#event.type), Types)],
    Page = lists:sublist(lists:sort(fun(A, B) -> maps:get(sequence, A) < maps:get(sequence, B) end, Events), Limit),
    Cursor = case Page of [] -> After; _ -> maps:get(sequence, lists:last(Page)) end,
    bounded(#{schema_version => 1, events => Page, next_cursor => Cursor, has_more => length(Events) > Limit,
        event_history => loom_event_history:projection(W)}).
%% Lists and aggregates share one authorized snapshot, before pagination. Host
%% policy callbacks run outside retryable storage transactions.
list_call(Instance, Context, #{totals := false} = Query) -> page(Instance, Context, Query);
list_call(Instance, Context, Query) ->
    collection(workflow_list, Instance, Context, Query, fun(Summaries, AsOf, Execution) ->
        case ordered_page(Summaries, Instance, Context, Query) of
            {error, _} = Error -> Error;
            {Page, Cursor, More} -> #{schema_version => 1, workflows => Page, next_cursor => Cursor,
                has_more => More, aggregate => aggregate_projection(Summaries, Query, AsOf, Execution)}
        end
    end).

%% A page without totals reads only as far as it needs, so it costs the same however
%% many runs are kept. A filter that few runs match may reach scan_limit first: the
%% page then ends early, with has_more and a cursor to go on from.
page(Instance, Context, Query) ->
    case loom_workflow:boundary(workflow_list, Context, Query) of
        ok ->
            Options = loom_instance:options(Instance),
            loom_telemetry:span(Options, workflow_list, fun() ->
                case {loom_authorization:check(Options, list, Context, Query),
                        decode_cursor(maps:get(cursor, Query, <<>>), cursor_binding(Instance, Context, Query))} of
                    {ok, {ok, first}} ->
                        page(Options, Context, Query, {maps:get(created_before_unix_ms, Query, 9007199254740991), <<>>},
                            maps:get(scan_limit, Query, 10000), [], Instance);
                    {ok, {ok, Boundary}} -> page(Options, Context, Query, Boundary, maps:get(scan_limit, Query, 10000), [], Instance);
                    {ok, Error} -> Error;
                    {Error, _} -> Error
                end
            end);
        Error -> Error
    end.
page(Options, Context, Query, Boundary, Left, Found, Instance) ->
    Limit = maps:get(limit, Query), Chunk = min(Left, max(Limit + 1, 200)),
    Store = loom_services:store(Options),
    case loom_store:read_transaction(Store, fun() -> loom_store:workflow_query_page(Store, maps:get(scope, Context),
            maps:get(created_from_unix_ms, Query, 0), Boundary, Chunk) end) of
        {ok, Projects} ->
            Read = [{loom_workflow:summary(P), P} || P <- Projects],
            All = Found ++ [S || {S, P} <- Read, in_scope(P, Context), matches(S, Query),
                ok =:= loom_authorization:check(Options, read, Context, #{workflow_id => maps:get(workflow_id, S)}),
                matches_where(P, maps:get(where, Query, []), Options)],
            Last = case Read of [] -> Boundary; _ -> creation_key(element(1, lists:last(Read))) end,
            End = length(Read) < Chunk,
            case length(All) > Limit of
                true -> Page = lists:sublist(All, Limit), page_reply(Page, creation_key(lists:last(Page)), true, Instance, Context, Query);
                false when End; Left =< Chunk -> page_reply(All, Last, not End, Instance, Context, Query);
                false -> page(Options, Context, Query, Last, Left - Chunk, All, Instance)
            end;
        {error, Reason} -> loom_workflow:error_result(Reason)
    end.
page_reply(Page, Last, More, Instance, Context, Query) ->
    bounded(#{schema_version => 1, workflows => Page, has_more => More, aggregate => null,
        next_cursor => case More of
            true -> encode_cursor(Last, cursor_binding(Instance, Context, Query));
            false -> maps:get(cursor, Query, <<>>)
        end}).

ordered_page(Summaries, Instance, Context, Query) ->
    case maps:get(order, Query, workflow_id) of
        workflow_id ->
            Sorted = lists:sort(fun(A, B) -> maps:get(workflow_id, A) < maps:get(workflow_id, B) end,
                [S || S <- Summaries, maps:get(workflow_id, S) > maps:get(after_id, Query)]),
            Page = lists:sublist(Sorted, maps:get(limit, Query)),
            Cursor = case Page of [] -> maps:get(after_id, Query); _ -> maps:get(workflow_id, lists:last(Page)) end,
            {Page, Cursor, length(Sorted) > length(Page)};
        created_desc ->
            Binding = cursor_binding(Instance, Context, Query),
            case decode_cursor(maps:get(cursor, Query, <<>>), Binding) of
                {error, _} = Error -> Error;
                {ok, Boundary} ->
                    %% Store traversal is already newest first, with ID as the
                    %% deterministic tie breaker. Status changes cannot move it.
                    Remaining = [S || S <- Summaries, Boundary =:= first orelse creation_key(S) < Boundary],
                    Page = lists:sublist(Remaining, maps:get(limit, Query)),
                    Cursor = case Page of [] -> maps:get(cursor, Query, <<>>);
                        _ -> encode_cursor(creation_key(lists:last(Page)), Binding) end,
                    {Page, Cursor, length(Remaining) > length(Page)}
            end
    end.
creation_key(S) -> {maps:get(created_at_unix_ms, S), maps:get(workflow_id, S)}.
cursor_binding(Instance, Context, Query) ->
    Filters = #{from => maps:get(created_from_unix_ms, Query, 0),
        before => maps:get(created_before_unix_ms, Query, 9007199254740991),
        status => maps:get(status, Query, all), search => maps:get(search, Query, <<>>),
        tag => maps:get(tag, Query, none), worker_build => maps:get(worker_build, Query, none),
        where => maps:get(where, Query, [])},
    %% Added later: present only when used, so earlier cursors stay valid.
    Named = maps:merge(Filters, maps:with([name], Query)),
    binary:encode_hex(crypto:hash(sha256, term_to_binary({maps:get(instance_id, loom_instance:options(Instance)),
        maps:get(scope, Context), Named}, [deterministic])), lowercase).
encode_cursor({Created, Id}, Binding) ->
    base64:encode(iolist_to_binary(json:encode(#{created => Created, id => Id, binding => Binding}))).
decode_cursor(<<>>, _) -> {ok, first};
decode_cursor(Cursor, Binding) ->
    try json:decode(base64:decode(Cursor)) of
        #{<<"created">> := Created, <<"id">> := Id, <<"binding">> := Binding} = Value
            when map_size(Value) =:= 3, is_integer(Created), Created >= 0, Created =< 9007199254740991,
                is_binary(Id), byte_size(Id) > 0, byte_size(Id) =< 256 -> {ok, {Created, Id}};
        _ -> loom_workflow:error_result(invalid_cursor)
    catch _:_ -> loom_workflow:error_result(invalid_cursor) end.

aggregate_call(Instance, Context, Query) ->
    collection(workflow_aggregate, Instance, Context, Query,
        fun(Summaries, AsOf, Execution) -> aggregate_projection(Summaries, Query, AsOf, Execution) end).

history_call(Instance, Context, Query) ->
    case loom_workflow:boundary(workflow_history, Context, Query) of
        ok ->
            Options = loom_instance:options(Instance),
            loom_telemetry:span(Options, workflow_history, fun() ->
                case loom_authorization:check(Options, list, Context, Query) of
                    ok ->
                        Snapshot = loom_store:read_transaction(loom_services:store(Options), fun() ->
                            case loom_store:workflow_query_finishes(loom_services:store(Options), maps:get(scope, Context),
                                loom_history:statuses(Query), maps:get(from_unix_ms, Query), maps:get(before_unix_ms, Query),
                                maps:get(scan_limit, Query, 10000)) of
                                {ok, Projects} -> {ok, [loom_history:summary(P) || P <- Projects, in_scope(P, Context)],
                                    loom_clock:now_ms()};
                                Error -> Error
                            end
                        end),
                        case Snapshot of
                            {ok, Candidates, AsOf} ->
                                Visible = [S || S <- Candidates, matches_search(S, maps:get(search, Query, <<>>)),
                                    ok =:= loom_authorization:check(Options, read, Context,
                                        #{workflow_id => maps:get(workflow_id, S)})],
                                bounded(loom_history:project(Visible, Query, AsOf));
                            {error, Reason} -> loom_workflow:error_result(Reason)
                        end;
                    Error -> Error
                end
            end);
        Error -> Error
    end.

collection(Type, Instance, Context, Query, Fun) ->
    case loom_workflow:boundary(Type, Context, Query) of
        ok ->
            Options = loom_instance:options(Instance),
            loom_telemetry:span(Options, Type, fun() ->
                case loom_authorization:check(Options, list, Context, Query) of
                    ok ->
                        Result = loom_store:read_transaction(loom_services:store(Options), fun() ->
                            case loom_store:workflow_query_range(loom_services:store(Options), maps:get(scope, Context),
                                maps:get(created_from_unix_ms, Query, 0),
                                maps:get(created_before_unix_ms, Query, 9007199254740991),
                                maps:get(scan_limit, Query, 10000)) of
                                {ok, Projects} -> {ok, [{loom_workflow:summary(P), P} || P <- Projects, in_scope(P, Context)],
                                    loom_clock:now_ms()};
                                Error -> Error
                            end
                        end),
                        case Result of
                            {ok, Candidates, AsOf} ->
                                Visible = [{S, P} || {S, P} <- Candidates, matches(S, Query),
                                    ok =:= loom_authorization:check(Options, read, Context,
                                        #{workflow_id => maps:get(workflow_id, S)}),
                                    matches_where(P, maps:get(where, Query, []), Options)],
                                Execution = case maps:get(include_execution, Query, false) of
                                    true -> loom_execution_view:project([P || {_, P} <- Visible], Options, Context, Query, AsOf);
                                    false -> undefined
                                end,
                                case Fun([S || {S, _} <- Visible], AsOf, Execution) of
                                    {error, _} = Error -> Error;
                                    Value ->
                                        Usage = case maps:get(include_usage, Query, false) of
                                            true -> loom_usage_view:project([P || {_, P} <- Visible], [P || {_, P} <- Candidates], Options, Context, Query);
                                            false -> undefined
                                        end,
                                        bounded(with_usage(Type, Value, Usage))
                                end;
                            {error, Reason} -> loom_workflow:error_result(Reason)
                        end;
                    Error -> Error
                end
            end);
        Error -> Error
    end.

with_usage(_, Value, undefined) -> Value;
with_usage(workflow_list, Value, Usage) ->
    Value#{aggregate => (maps:get(aggregate, Value))#{usage => Usage}};
with_usage(workflow_aggregate, Value, Usage) -> Value#{usage => Usage}.

in_scope(Project, Context) ->
    case loom_workflow:metadata(Project) of
        #{context := #{scope := Scope}} -> Scope =:= maps:get(scope, Context);
        _ -> false
    end.

aggregate_projection(Summaries, Query, AsOf, Execution) ->
    Base = aggregate_projection(Summaries, Query, AsOf),
    case Execution of undefined -> Base; _ -> Base#{execution => Execution} end.

aggregate_projection(Summaries, Query, AsOf) ->
    Statuses = [running, waiting_for_approval, paused, cancelling, completed, failed, rejected, cancelled, suspended, held],
    Counts = lists:foldl(fun(S, Acc) -> maps:update_with(maps:get(status, S), fun(N) -> N + 1 end, Acc) end,
        maps:from_list([{Status, 0} || Status <- Statuses]), Summaries),
    Terminal = [S || S <- Summaries, lists:member(maps:get(status, S), [completed, failed, rejected, cancelled])],
    Durations = [D || S <- Terminal, D <- [maps:get(duration_ms, S)], is_integer(D)],
    Known = length(Durations),
    #{schema_version => 1, as_of_unix_ms => AsOf, total => length(Summaries), by_status => Counts,
        time_basis => created_at, created_from_unix_ms => maps:get(created_from_unix_ms, Query, null),
        created_before_unix_ms => maps:get(created_before_unix_ms, Query, null),
        terminal_duration => #{known_count => Known, unknown_count => length(Terminal) - Known,
            mean_ms => case Known of 0 -> null; _ -> lists:sum(Durations) div Known end,
            min_ms => case Known of 0 -> null; _ -> lists:min(Durations) end,
            max_ms => case Known of 0 -> null; _ -> lists:max(Durations) end}}.

with_workflow(Type, Instance, Context, Query, Fun) ->
    with_workflow(Type, Instance, Context, Query, Fun, fun(Result, _) -> Result end).
with_workflow(Type, Instance, Context, Query, Fun, After) ->
    case loom_workflow:boundary(Type, Context, Query) of
        ok ->
            Options = loom_instance:options(Instance),
            loom_telemetry:span(Options, Type, fun() ->
                Result = case loom_workflow:lookup(Options, Context, maps:get(workflow_id, Query)) of
                    {ok, Project} ->
                        case loom_authorization:check(Options, read, Context, #{workflow_id => Project#project.id}) of
                            ok ->
                                %% Authorization is a host callback and stays outside
                                %% retryable transactions. Read a coherent projection
                                %% from fresh records after it grants access.
                                loom_store:read_transaction(loom_services:store(Options), fun() ->
                                    case loom_workflow:lookup(Options, Context, Project#project.id) of
                                        {ok, Current} -> Fun(Current, Options);
                                        Error -> Error
                                    end
                                end);
                            Error -> Error
                        end;
                    Error -> Error
                end,
                %% Related-target policies run outside the coherent source read,
                %% but still inside this API's telemetry/result boundary.
                After(Result, Options)
            end);
        Error -> Error
    end.
bounded(Value) ->
    case iolist_size(json:encode(Value)) =< 1048576 of
        true -> {ok, Value};
        false -> loom_workflow:error_result(output_limit_exceeded)
    end.

%% Filter authorized summaries before slicing a page; a filtered page must not
%% silently omit matches that happen to follow unfiltered records.
matches(Summary, Query) ->
    Status = maps:get(status, Query, maps:get(status, Summary)),
    Created = maps:get(created_at_unix_ms, Summary),
    InRange = Created >= maps:get(created_from_unix_ms, Query, 0) andalso
        Created < maps:get(created_before_unix_ms, Query, 9007199254740991),
    InRange andalso Status =:= maps:get(status, Summary) andalso matches_search(Summary, maps:get(search, Query, <<>>))
        andalso matches_tag(Summary, maps:get(tag, Query, none))
        andalso (not maps:is_key(name, Query) orelse maps:get(name, Summary) =:= maps:get(name, Query))
        andalso (not maps:is_key(worker_build, Query) orelse maps:get(worker_build, Summary, null) =:= maps:get(worker_build, Query)).
%% Search attributes: every condition matches the run's metadata (set by its steps
%% or the application) or its input, as `{"metadata": ..., "input": ...}`.
%% Metadata is read only when a condition needs it. Encrypted values cannot match.
matches_where(_, [], _) -> true;
matches_where(P, Where, Options) ->
    Metadata = case lists:any(fun(#{path := [Root | _]}) -> Root =:= <<"metadata">> end,
            lists:append([loom_condition:leaves(C) || C <- Where])) of
        true -> loom_run_metadata:get(Options, P#project.id);
        false -> #{}
    end,
    %% A compact collection row (PostgreSQL) leaves the input out; read the run.
    Input = case maps:find(input, maps:get(submission, loom_workflow:metadata(P))) of
        {ok, I} -> I;
        error ->
            {ok, Full} = loom_store:get(loom_services:store(Options), projects, P#project.id),
            maps:get(input, maps:get(submission, loom_workflow:metadata(Full)))
    end,
    Value = #{<<"metadata">> => Metadata, <<"input">> => Input},
    lists:all(fun(C) -> loom_condition:matches(C, Value) end, Where).
matches_tag(_, none) -> true;
matches_tag(Summary, Tag) -> lists:member(Tag, maps:get(tags, Summary, [])).
matches_search(_, <<>>) -> true;
matches_search(Summary, Search) ->
    Text = string:casefold(iolist_to_binary(lists:join(<<" ">>,
        [maps:get(name, Summary), maps:get(host_run_id, Summary), maps:get(workflow_id, Summary)]))),
    binary:match(Text, string:casefold(Search)) =/= nomatch.

%% Public lifecycle/durability boundary; internal callbacks retain exceptions.
schedule(Instance, Context, Value) ->
    loom_api:call(fun() -> schedule_call(Instance, Context, Value) end).

schedules(Instance, Context, Value) ->
    loom_api:call(fun() -> schedules_call(Instance, Context, Value) end).

schedule_history(Instance, Context, Value) ->
    loom_api:call(fun() -> schedule_history_call(Instance, Context, Value) end).

schedule_result(Instance, Context, Value) ->
    loom_api:call(fun() -> schedule_result_call(Instance, Context, Value) end).

measurements(Instance, Context, Value) ->
    loom_api:call(fun() -> measurements_call(Instance, Context, Value) end).

budget(Instance, Context, Value) ->
    loom_api:call(fun() -> budget_call(Instance, Context, Value) end).

budget_result(Instance, Context, Value) ->
    loom_api:call(fun() -> budget_result_call(Instance, Context, Value) end).

outstanding_capacity(Instance, Context, Value) ->
    loom_api:call(fun() -> outstanding_capacity_call(Instance, Context, Value) end).

outstanding_capacity_result(Instance, Context, Value) ->
    loom_api:call(fun() -> outstanding_capacity_result_call(Instance, Context, Value) end).

capacity(Instance, Context, Value) ->
    loom_api:call(fun() -> capacity_call(Instance, Context, Value) end).

capacity_result(Instance, Context, Value) ->
    loom_api:call(fun() -> capacity_result_call(Instance, Context, Value) end).

bulk_result(Instance, Context, Value) ->
    loom_api:call(fun() -> bulk_result_call(Instance, Context, Value) end).

bulk_preview(Instance, Context, Value) ->
    loom_api:call(fun() -> loom_bulk:preview(Instance, Context, Value) end).

get(Instance, Context, Value) ->
    loom_api:call(fun() -> get_call(Instance, Context, Value) end).

attempts(Instance, Context, Value) ->
    loom_api:call(fun() -> collection_call(Instance, fun() -> attempts_call(Instance, Context, Value) end) end).

attempt(Instance, Context, Value) ->
    loom_api:call(fun() -> attempt_call(Instance, Context, Value) end).

child_runs(Instance, Context, Value) ->
    loom_api:call(fun() -> child_runs_call(Instance, Context, Value) end).

spans(Instance, Context, Value) ->
    loom_api:call(fun() -> spans_call(Instance, Context, Value) end).

activity(Instance, Context, Value) ->
    loom_api:call(fun() -> activity_call(Instance, Context, Value) end).

events(Instance, Context, Value) ->
    loom_api:call(fun() -> events_call(Instance, Context, Value) end).

list(Instance, Context, Value) ->
    loom_api:call(fun() -> collection_call(Instance, fun() -> list_call(Instance, Context, Value) end) end).

aggregate(Instance, Context, Value) ->
    loom_api:call(fun() -> collection_call(Instance, fun() -> aggregate_call(Instance, Context, Value) end) end).

attention(Instance, Context, Value) ->
    loom_api:call(fun() -> collection_call(Instance, fun() -> loom_attention:query(Instance, Context, Value) end) end).

history(Instance, Context, Value) ->
    loom_api:call(fun() -> collection_call(Instance, fun() -> history_call(Instance, Context, Value) end) end).

executors(Instance, Context, Value) ->
    loom_api:call(fun() -> executors_call(Instance, Context, Value) end).

telemetry(Instance, Context, Value) ->
    loom_api:call(fun() -> telemetry_call(Instance, Context, Value) end).

collection_call(Instance,Fun) ->
    case loom_services:store(loom_instance:options(Instance)) of
        {loom_store_pg,_}->loom_query_worker:call(Fun);
        _->Fun()
    end.

sessions(Instance, Context, Value) ->
    loom_api:call(fun() -> collection_call(Instance,
        fun() -> loom_sessions:query(Instance, Context, Value) end) end).

resources(Instance, Context, Query) ->
    loom_api:call(fun() ->
        case loom_workflow:boundary(service_resources, Context, Query) of
            ok -> loom_resource_view:query(Instance, Context);
            Error -> Error
        end
    end).

event_feed(Instance, Context, Value) ->
    loom_api:call(fun() -> collection_call(Instance,
        fun() -> loom_discovery:query(events, Instance, Context, Value) end) end).
scheduled_runs(Instance, Context, Value) ->
    loom_api:call(fun() -> collection_call(Instance,
        fun() -> loom_discovery:query(scheduled, Instance, Context, Value) end) end).
