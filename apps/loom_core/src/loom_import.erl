%% Trusted, offline host administration for generic standalone Mnesia records.
%% Preview returns only counts/identity, never stored authority or effect receipts.
-module(loom_import).
-include_lib("loom_store/include/loom_store.hrl").
-export([preview/2, apply/3]).

preview(Instance, Scope) -> protect(fun() ->
    {_, _, Summary} = prepare(Instance, Scope),
    case loom_store_import:target(Instance, maps:get(digest, Summary)) of
        fresh -> {ok, Summary};
        {replay, Receipt} -> {ok, Receipt}
    end
end).

apply(Instance, Scope, Digest) -> protect(fun() ->
    {Snapshot, Rows, Summary} = prepare(Instance, Scope),
    require(Digest =:= maps:get(digest, Summary), source_changed),
    loom_store_import:commit(Instance, Snapshot, Rows, Summary)
end).

protect(Fun) ->
    try
        require(not mnesia:is_transaction(), nested_transaction),
        require(mnesia:system_info(is_running) =:= yes, mnesia_not_running),
        Fun()
    catch
        throw:{import_error, Reason} -> {error, Reason};
        error:_ -> {error, invalid_source};
        exit:_ -> {error, store_unavailable}
    end.

prepare(Instance, Scope) ->
    valid(context, #{schema_version => 1, scope => Scope,
        actor => #{id => <<"import-preflight">>, authority_ref => <<"host-administration">>}}),
    require(is_binary(Instance) andalso byte_size(Instance) > 0 andalso byte_size(Instance) =< 256
        andalso unicode:characters_to_binary(Instance, utf8, utf8) =:= Instance, invalid_instance_id),
    Snapshot = loom_store_import:snapshot(),
    Rows = lists:append([convert(T) || T <- Snapshot]),
    Projects = maps:from_list([{P#project.id, P} || {projects, P} <- Rows]),
    require(map_size(Projects) > 0, empty_source),
    Tasks = maps:from_list([{T#task.id, T} || {tasks, T} <- Rows]),
    Executions = maps:from_list([{E#execution.id, E} || {executions, E} <- Rows]),
    lists:foreach(fun(P) -> project(P, Instance, Scope, Tasks) end, maps:values(Projects)),
    lists:foreach(fun({Table, R}) -> reference(Table, R, Projects, Tasks, Executions) end, Rows),
    [{loom_mnesia_counters, loom_mnesia_counters, [key, value], Counters}] =
        [T || T = {loom_mnesia_counters, _, _, _} <- Snapshot],
    require(Counters =:= [] orelse (length(Counters) =:= 1 andalso
        element(2, hd(Counters)) =:= global andalso is_integer(element(3, hd(Counters))) andalso
        element(3, hd(Counters)) >= 0), invalid_source_counter),
    High = case Counters of [] -> 0; [{_, global, N}] -> N end,
    Floor = lists:foldl(fun({_, R}, N) -> max(N, allocated(element(2, R))) end, High, Rows),
    Counts = maps:from_list([{T, length([ok || {Name, _} <- Rows, Name =:= T])}
        || {T, _, _} <- specs()]),
    {Snapshot, Rows, #{schema_version => 1, instance_id => Instance, scope => Scope,
        digest => loom_store_import:digest(Snapshot), counts => Counts, counter_floor => Floor}}.

convert({loom_mnesia_counters, loom_mnesia_counters, [key, value], _}) -> [];
convert({Physical, Name, Attributes, Values}) ->
    case [{T, N, A} || {T, N, A} <- specs(), physical(T) =:= atom_to_list(Physical)] of
        [{Table, ExpectedName, ExpectedAttributes}] ->
            require(Name =:= ExpectedName andalso (Attributes =:= ExpectedAttributes orelse
                Attributes =:= legacy_attributes(Name)), incompatible_source_table),
            lists:foreach(fun(R) -> require(is_tuple(R) andalso tuple_size(R) =:= length(Attributes) + 1,
                invalid_source_record) end, Values),
            [{Table, normalized(Table, Name, R)} || R <- Values];
        [] ->
            %% Empty retired product tables may remain in a generic database.
            require(Values =:= [], unsupported_source_table), []
    end.

normalized(Table, Name, R) ->
    require(is_tuple(R) andalso element(1, R) =:= Name, invalid_source_record),
    Converted = loom_store_legacy:record(Name, R),
    {Table, Name, Attributes} = lists:keyfind(Table, 1, specs()),
    require(tuple_size(Converted) =:= length(Attributes) + 1, unsupported_source_record),
    require(R =:= Converted orelse safe_legacy(Name, R), unsupported_product_record),
    Converted.

project(P, Instance, Scope, Tasks) ->
    W = loom_workflow:metadata(P),
    require(is_map(W), unsupported_product_record),
    require(maps:get(instance_id, W) =:= Instance andalso
        maps:get(scope, maps:get(context, W)) =:= Scope, identity_mismatch),
    valid(context, maps:get(context, W)),
    Command = maps:get(submission, W), valid(submission, Command),
    require(maps:get(definition, W) =:= maps:get(definition, Command), invalid_definition),
    {ok, Digest} = loom_protocol:digest(submission, Command),
    require(maps:get(digest, W) =:= Digest andalso
        loom_workflow:id(Instance, Scope, maps:get(command_id, Command)) =:= P#project.id, identity_mismatch),
    require(is_integer(maps:get(revision, W)) andalso maps:get(revision, W) >= 0 andalso
        is_integer(maps:get(created_at, W)) andalso is_integer(maps:get(deadline, W)) andalso
        is_map(maps:get(commands, W)) andalso is_map(maps:get(statuses, W)), invalid_workflow_metadata),
    require(lists:member(P#project.status, [active, cancelling, suspended, completed, failed, cancelled, rejected]), invalid_workflow_status),
    require(maps:get(status, maps:get(retry_schedule, W, #{}), none) =/= scheduled, pending_retry_schedule),
    Expected = loom_workflow:tasks(P),
    require(length(Expected) =:= map_size(maps:get(task_ids, W)), invalid_task_graph),
    lists:foreach(fun(T) ->
        Actual = maps:get(T#task.id, Tasks),
        require({Actual#task.project_id, Actual#task.title, Actual#task.dependencies, Actual#task.worker_type}
            =:= {T#task.project_id, T#task.title, T#task.dependencies, T#task.worker_type}, invalid_task_graph),
        require(P#project.status =/= completed orelse Actual#task.status =:= completed, inconsistent_completed_workflow)
    end, Expected),
    require(lists:all(fun(K) -> lists:member(K, maps:values(maps:get(task_ids, W))) end,
        maps:keys(maps:get(statuses, W))), invalid_task_graph).

reference(projects, _, _, _, _) -> ok;
reference(tasks, T, Ps, _, _) ->
    W = loom_workflow:metadata(maps:get(T#task.project_id, Ps)),
    require(lists:member(T#task.id, maps:values(maps:get(task_ids, W))), orphan_task),
    require(is_map(T#task.retry_policy) andalso is_list(T#task.execution_history), invalid_task),
    require(lists:member(T#task.status, [created, waiting_dependencies, ready, queued,
        running, waiting_gate, completed, failed, rejected, cancelled, uncertain]), invalid_task_status);
reference(executions, E, Ps, Ts, _) ->
    P = maps:get(E#execution.project_id, Ps), T = maps:get(E#execution.task_id, Ts),
    require(T#task.project_id =:= P#project.id, orphan_execution),
    require(is_integer(E#execution.attempt) andalso E#execution.attempt > 0 andalso
        is_map(E#execution.result), invalid_execution),
    require(lists:member(E#execution.status, [queued, running, completed, failed, denied, cancelled, uncertain, superseded]), invalid_execution),
    require(not lists:member(E#execution.status, [queued, running]) orelse
        lists:member(P#project.status, [active, cancelling]), inconsistent_execution_status),
    case maps:find(intent, E#execution.result) of
        error -> ok; %% Missing historic evidence remains unknown to reconciliation/budgets.
        {ok, Envelope} ->
            valid(operation, Envelope),
            Expected = loom_workflow:envelope(P, T, E#execution.id),
            Keys = [instance_id, scope, workflow_id, task_id, attempt_id, operation_id, operation, operation_version, deadline_unix_ms],
            require(maps:with(Keys, Envelope) =:= maps:with(Keys, Expected), identity_mismatch),
            case maps:find(result, E#execution.result) of
                error -> ok;
                {ok, Result} -> require(element(1, loom_protocol:validate_result(Envelope, Result)) =:= ok, invalid_result)
            end
    end;
reference(events, E, Ps, Ts, _) ->
    require(is_integer(E#event.id) andalso E#event.id >= 0, invalid_event_id),
    owner(E#event.project_id, E#event.task_id, Ps, Ts);
reference(notifications, N, Ps, Ts, _) -> owner(N#notification.project_id, N#notification.task_id, Ps, Ts);
reference(activity, A, _, _, Es) ->
    require(maps:is_key(A#activity.id, Es) andalso is_map(A#activity.data), orphan_activity),
    D = A#activity.data,
    require(is_list(maps:get(entries, D)) andalso is_integer(maps:get(next_sequence, D)) andalso
        maps:get(next_sequence, D) > 0, invalid_activity);
reference(cost_ledger, #cost_ledger_entry{data = D}, Ps, _, _) ->
    require(is_map(D) andalso maps:is_key(project_id, D) andalso maps:is_key(amount, D)
        andalso maps:is_key(at, D), unsupported_cost_ledger),
    require(maps:is_key(maps:get(project_id, D), Ps) andalso is_number(maps:get(amount, D))
        andalso maps:get(amount, D) >= 0 andalso is_integer(maps:get(at, D)), unsupported_cost_ledger).

owner(P, undefined, Ps, _) -> require(maps:is_key(P, Ps), orphan_record);
owner(P, T, Ps, Ts) -> require(maps:is_key(P, Ps) andalso (maps:get(T, Ts))#task.project_id =:= P, orphan_record).
valid(Type, Value) -> require(element(1, loom_protocol:validate(Type, Value)) =:= ok, invalid_source_contract).
require(true, _) -> ok;
require(false, Reason) -> throw({import_error, Reason}).
allocated(N) when is_integer(N), N >= 0 -> N;
allocated(<<"execution-", N/binary>>) -> try max(0, binary_to_integer(N)) catch error:badarg -> 0 end;
allocated(<<"notification-", N/binary>>) -> try max(0, binary_to_integer(N)) catch error:badarg -> 0 end;
allocated(<<"cost-", N/binary>>) -> try max(0, binary_to_integer(N)) catch error:badarg -> 0 end;
allocated(_) -> 0.
physical(T) -> "loom_engine_" ++ atom_to_list(T).

specs() -> [{projects, project, record_info(fields, project)}, {tasks, task, record_info(fields, task)},
    {executions, execution, record_info(fields, execution)}, {events, event, record_info(fields, event)},
    {notifications, notification, record_info(fields, notification)},
    {activity, activity, record_info(fields, activity)}, {cost_ledger, cost_ledger_entry, record_info(fields, cost_ledger_entry)}].

legacy_attributes(project) -> [id, objective_document, requested_by, autonomy_level, status, created_at, planning_context, acceptance];
legacy_attributes(task) -> [id, project_id, title, description, acceptance_criteria, dependencies, priority,
    expected_files, worker_type, timeout, retry_policy, base_commit, branch, worktree, execution_history,
    validation_history, review_history, repair_history, repair_instructions, status, requested_by, autonomy_level];
legacy_attributes(execution) -> [id, project_id, task_id, attempt, status, adapter, model, runtime, location,
    queued_at, started_at, heartbeat_at, finished_at, duration_ms, exit_status, timed_out, cancellation,
    branch, worktree, base_commit, commit_sha, changed_files, log_ref, output, token_usage, cost, result];
legacy_attributes(_) -> unsupported.

%% Refuse to silently discard product-specific state in pre-extraction tuples.
safe_legacy(project, R) -> element(3, R) =:= undefined andalso
    lists:member(element(9, R), [#{}, #{status => disabled, round => 0, history => []}]);
safe_legacy(task, R) -> defaults(R, [{5, undefined}, {6, []}, {9, []}, {11, undefined},
    {13, undefined}, {14, undefined}, {15, undefined}, {17, []}, {18, []}, {19, []}, {20, <<>>}]);
safe_legacy(execution, R) -> defaults(R, [{7, undefined}, {8, undefined}, {9, local}, {10, #{}},
    {17, false}, {18, #{}}, {19, undefined}, {20, undefined}, {21, undefined},
    {22, undefined}, {23, []}, {24, undefined}, {26, #{}}, {27, undefined}]);
safe_legacy(_, _) -> false.
defaults(R, Values) -> lists:all(fun({N, V}) -> element(N, R) =:= V end, Values).
