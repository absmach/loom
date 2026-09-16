-module(loom_code_api).

-include("loom_code_store.hrl").

-export([
    submit/1,
    status/1,
    approve/2,
    projects/0,
    overview/0,
    task/1,
    cancel/3,
    resolve/3,
    mcp_call/3,
    context_requests/1,
    answer/3,
    intakes/0, intake/1, answer_intake/4, cancel_intake/2,
    acceptance/1, resolve_acceptance/4
]).

acceptance(ProjectId) ->
    case loom_code_store:get(projects, ProjectId) of
        {ok, Project} -> {ok, #{project_id => ProjectId, project_status => Project#project.status,
            acceptance => Project#project.acceptance, available_actions => acceptance_actions(Project)}};
        _ -> {error, project_not_found}
    end.

resolve_acceptance(ProjectId, Round, Action, Actor)
        when is_integer(Round), Round > 0, (Action =:= retry orelse Action =:= abandon),
             is_binary(Actor), byte_size(Actor) > 0, byte_size(Actor) =< 256 ->
    case loom_code_store:get(projects, ProjectId) of
        {ok, _} -> with_project_child(ProjectId, loom_code_project_coordinator, fun(Coordinator) ->
            case loom_code_project_coordinator:resolve_acceptance(Coordinator, Round, Action, Actor) of
                ok -> acceptance(ProjectId);
                Error -> Error
            end
        end);
        _ -> {error, project_not_found}
    end;
resolve_acceptance(_, _, _, _) -> {error, invalid_acceptance_resolution}.

intakes() -> {ok, loom_intake:list()}.
intake(Id) -> loom_intake:get(Id).
answer_intake(Id, Round, Answer, Actor) ->
    loom_planner:answer_intake(loom_planner, Id, Round, Answer, Actor).
cancel_intake(Id, Actor) -> loom_planner:cancel_intake(loom_planner, Id, Actor).

mcp_call(Token, Name, Args) -> loom_context:call(Token, Name, Args).
context_requests(ProjectId) ->
    case loom_code_store:get(projects, ProjectId) of
        {ok, _} -> {ok, loom_context:requests(ProjectId)};
        _ -> {error, project_not_found}
    end.
answer(Id, Answer, Actor) ->
    case loom_context:resolve(Id, Answer, Actor) of
        {ok, #{task_id := TaskId}} = Result ->
            case loom_code_store:get(tasks, TaskId) of
                {ok, Task} -> case find_task_pid(Task) of
                    {ok, Pid} -> loom_code_task:context_resolved(Pid);
                    _ -> ok
                end;
                _ -> ok
            end,
            Result;
        Error -> Error
    end.

submit(Markdown) ->
    case loom_planner:plan_and_start(loom_planner, Markdown) of
        {ok, #{project := Project, tasks := Tasks}} ->
            {ok, #{project_id => Project#project.id, task_count => length(Tasks)}};
        {ok, #{intake_id := _} = Intake} -> {ok, Intake};
        {error, Reason} ->
            {error, Reason}
    end.

status(ProjectId) ->
    case loom_code_store:get(projects, ProjectId) of
        {ok, Project} ->
            Tasks = project_tasks(ProjectId),
            Runtime = project_runtime(ProjectId),
            {ok, #{
                project => project_map(Project, Tasks),
                tasks => [task_map(Task, Tasks, Runtime) || Task <- Tasks],
                executions => [execution_map(Execution) || Execution <- project_executions(ProjectId)],
                merges => [merge_map(Merge) || Merge <- project_merges(ProjectId)],
                events => recent_events(ProjectId, 50),
                context_requests => loom_context:requests(ProjectId),
                attention => acceptance_attention(Project) ++ attention(Tasks, Runtime),
                capacity => capacity_map()
            }};
        {error, not_found} ->
            {error, project_not_found}
    end.

overview() ->
    StoredProjects = sorted_projects(),
    ProjectEntries = [{Project, project_tasks(Project#project.id)} || Project <- StoredProjects],
    RuntimeByProject = maps:from_list([
        {Project#project.id, project_runtime(Project#project.id)} || Project <- StoredProjects
    ]),
    AllAttention = lists:append([
        acceptance_attention(Project) ++ attention(Tasks, maps:get(Project#project.id, RuntimeByProject))
     || {Project, Tasks} <- ProjectEntries
    ]),
    Executions = lists:sort(
        fun execution_newer/2,
        [execution_map(Execution) || Execution <- loom_code_store:list(executions)]
    ),
    Capacity = capacity_map(),
    SystemStatus = case maps:get(status, Capacity, unavailable) of
        available -> healthy;
        _ -> degraded
    end,
    {ok, #{
        system => #{status => SystemStatus, node => node(), observed_at => erlang:system_time(millisecond)},
        capacity => Capacity,
        attention => AllAttention,
        projects => [project_map(Project, Tasks) || {Project, Tasks} <- ProjectEntries],
        executions => lists:sublist(Executions, 25),
        events => recent_global_events(StoredProjects, 30)
    }}.

task(TaskId) ->
    case loom_code_store:get(tasks, TaskId) of
        {ok, Task} ->
            Tasks = project_tasks(Task#task.project_id),
            Runtime = project_runtime(Task#task.project_id),
            {ok, #{
                task => task_map(Task, Tasks, Runtime),
                executions => [execution_map(Execution) || Execution <- task_executions(TaskId)],
                merges => [merge_map(Merge) || Merge <- task_merges(TaskId)],
                events => [event_map(Event) || Event <- task_events(Task)],
                capacity => capacity_map()
            }};
        {error, not_found} ->
            {error, task_not_found}
    end.

approve(TaskId, ApprovedBy) ->
    case loom_code_store:get(tasks, TaskId) of
        {ok, Task} -> approve_task(Task, ApprovedBy);
        {error, not_found} -> {error, task_not_found}
    end.

cancel(TaskId, Actor, Reason) ->
    case loom_code_store:get(tasks, TaskId) of
        {ok, Task} ->
            with_project_child(Task#task.project_id, loom_code_scheduler, fun(Scheduler) ->
                case loom_code_scheduler:cancel(Scheduler, TaskId, Actor, Reason) of
                    ok -> {ok, #{task_id => TaskId, cancelled_by => Actor, reason => Reason}};
                    {error, CancelReason} -> {error, CancelReason}
                end
            end);
        {error, not_found} -> {error, task_not_found}
    end.

resolve(TaskId, Resolution, Actor) when Resolution =:= retry; Resolution =:= abandon ->
    case loom_code_store:get(tasks, TaskId) of
        {ok, #task{status = escalated_for_human_review} = Task} ->
            case find_task_pid(Task) of
                {ok, TaskPid} ->
                    ok = loom_code_task:resolve_escalation(TaskPid, Resolution),
                    ok = loom_code_store:append_event(#event{
                        id = loom_code_store:next_event_id(),
                        project_id = Task#task.project_id,
                        task_id = TaskId,
                        type = escalation_resolved,
                        payload = #{resolution => Resolution, actor => Actor},
                        at = erlang:system_time(second)
                    }),
                    {ok, #{task_id => TaskId, resolution => Resolution, resolved_by => Actor}};
                {error, Reason} -> {error, Reason}
            end;
        {ok, _Task} -> {error, task_not_escalated};
        {error, not_found} -> {error, task_not_found}
    end;
resolve(_TaskId, _Resolution, _Actor) ->
    {error, invalid_resolution}.

projects() ->
    {ok, [project_map(Project, project_tasks(Project#project.id)) || Project <- sorted_projects()]}.

approve_task(Task, ApprovedBy) ->
    with_project_child(Task#task.project_id, loom_merge_coordinator, fun(MergeCoordinator) ->
        case loom_merge_coordinator:approve(MergeCoordinator, Task#task.id, ApprovedBy) of
            ok -> {ok, #{task_id => Task#task.id, approved_by => ApprovedBy}};
            {error, Reason} -> {error, Reason}
        end
    end).

find_task_pid(Task) ->
    with_project_child(Task#task.project_id, loom_code_project_coordinator, fun(Coordinator) ->
        try {ok, loom_code_project_coordinator:get_task_pid(Coordinator, Task#task.id)}
        catch _:_ -> {error, task_not_running}
        end
    end).

with_project_child(ProjectId, ChildId, Fun) ->
    case loom_code_project_sup_sup:project_pid(ProjectId) of
        {ok, ProjectSup} ->
            case find_child(ProjectSup, ChildId) of
                {ok, Pid} -> Fun(Pid);
                {error, _} -> {error, project_not_running}
            end;
        {error, not_found} ->
            {error, project_not_running}
    end.

sorted_projects() ->
    lists:sort(fun(A, B) -> A#project.id =< B#project.id end, loom_code_store:list(projects)).

project_tasks(ProjectId) ->
    lists:sort(fun(A, B) -> A#task.id =< B#task.id end,
        loom_code_store:list_by(tasks, fun(Task) -> Task#task.project_id =:= ProjectId end)).

project_executions(ProjectId) ->
    lists:sort(fun execution_record_newer/2,
        loom_code_store:list_by(executions, fun(Execution) -> Execution#execution.project_id =:= ProjectId end)).

task_executions(TaskId) ->
    lists:sort(fun execution_record_newer/2,
        loom_code_store:list_by(executions, fun(Execution) -> Execution#execution.task_id =:= TaskId end)).

project_merges(ProjectId) ->
    lists:sort(fun(A, B) -> safe_number(A#merge.at) =< safe_number(B#merge.at) end,
        loom_code_store:list_by(merges, fun(Merge) -> Merge#merge.project_id =:= ProjectId end)).

task_merges(TaskId) ->
    lists:sort(fun(A, B) -> safe_number(A#merge.at) >= safe_number(B#merge.at) end,
        loom_code_store:list_by(merges, fun(Merge) -> Merge#merge.task_id =:= TaskId end)).

task_events(Task) ->
    lists:reverse([
        Event || Event <- loom_code_store:list_events(Task#task.project_id), Event#event.task_id =:= Task#task.id
    ]).

project_map(Project, Tasks) ->
    Counts = state_counts(Tasks),
    Completed = maps:get(completed, Counts, 0),
    Total = length(Tasks),
    #{
        id => Project#project.id,
        status => Project#project.status,
        requested_by => Project#project.requested_by,
        autonomy_level => Project#project.autonomy_level,
        created_at => Project#project.created_at,
        planning_context => Project#project.planning_context,
        acceptance => Project#project.acceptance,
        available_actions => acceptance_actions(Project),
        objective => objective_map(Project#project.objective_document),
        task_count => Total,
        completed_count => Completed,
        progress => case Total of 0 -> 0; _ -> (Completed * 100) div Total end,
        state_counts => Counts
    }.

objective_map(#objective_document{} = Document) ->
    loom_objective:to_map(Document);
objective_map(undefined) -> #{};
objective_map(Value) when is_map(Value) -> Value;
objective_map(Value) -> #{raw => Value}.

task_map(Task, Tasks, Runtime) ->
    PendingApproval = lists:member(Task#task.id, maps:get(pending_approval, Runtime, [])),
    Interrupted = maps:get(reconciliation_required, Runtime, false),
    Reason = case Interrupted of
        true -> #{kind => reconciliation_required};
        false -> task_reason(Task, Tasks, Runtime, PendingApproval)
    end,
    #{
        id => Task#task.id,
        project_id => Task#task.project_id,
        title => Task#task.title,
        description => Task#task.description,
        acceptance_criteria => Task#task.acceptance_criteria,
        status => Task#task.status,
        dependencies => Task#task.dependencies,
        priority => Task#task.priority,
        expected_files => Task#task.expected_files,
        worker_type => Task#task.worker_type,
        timeout => Task#task.timeout,
        retry_policy => Task#task.retry_policy,
        branch => Task#task.branch,
        worktree => Task#task.worktree,
        base_commit => Task#task.base_commit,
        execution_history => Task#task.execution_history,
        validation_history => Task#task.validation_history,
        review_history => Task#task.review_history,
        repair_history => Task#task.repair_history,
        repair_instructions => Task#task.repair_instructions,
        pending_context_requests => loom_context:pending(Task#task.id),
        waiting_reason => Reason,
        pending_approval => PendingApproval,
        available_actions => case Interrupted of true -> []; false -> available_actions(Task, PendingApproval) end
    }.

task_reason(#task{status = waiting_dependencies, dependencies = Dependencies}, Tasks, _Runtime, _Pending) ->
    Statuses = maps:from_list([{Task#task.id, Task#task.status} || Task <- Tasks]),
    WaitingFor = [Dependency || Dependency <- Dependencies, maps:get(Dependency, Statuses, undefined) =/= completed],
    case WaitingFor of
        [] -> #{kind => dependency_integration, waiting_for => Dependencies};
        _ -> #{kind => dependencies, waiting_for => WaitingFor}
    end;
task_reason(#task{id = TaskId, status = ready}, _Tasks, Runtime, _Pending) ->
    maps:get(TaskId, maps:get(pending, Runtime, #{}), #{kind => ready});
task_reason(#task{status = waiting_for_repair}, _Tasks, _Runtime, _Pending) ->
    #{kind => automatic_repair};
task_reason(#task{status = escalated_for_human_review, repair_history = History}, _Tasks, _Runtime, _Pending) when History =/= [] ->
    case last(History) of
        #{status := escalated} = Entry -> #{kind => repair_escalated, detail => Entry};
        _ -> #{kind => retry_policy_exhausted}
    end;
task_reason(#task{status = escalated_for_human_review}, _Tasks, _Runtime, _Pending) ->
    #{kind => retry_policy_exhausted};
task_reason(#task{id = Id, status = waiting_for_context}, _Tasks, _Runtime, _Pending) ->
    #{kind => context_required, requests => loom_context:pending(Id)};
task_reason(#task{status = completed}, _Tasks, _Runtime, true) ->
    #{kind => awaiting_merge_approval};
task_reason(#task{status = failed, execution_history = History}, _Tasks, _Runtime, _Pending) ->
    #{kind => failed, detail => last(History)};
task_reason(_Task, _Tasks, _Runtime, _Pending) -> undefined.

available_actions(#task{status = escalated_for_human_review}, _Pending) -> [retry, abandon];
available_actions(#task{status = waiting_for_repair}, _Pending) -> [cancel];
available_actions(#task{status = running}, _Pending) -> [cancel];
available_actions(#task{status = waiting_for_context}, _Pending) -> [cancel];
available_actions(#task{status = ready}, _Pending) -> [cancel];
available_actions(_Task, true) -> [approve];
available_actions(_Task, false) -> [].

execution_map(Execution) ->
    #{
        id => Execution#execution.id,
        project_id => Execution#execution.project_id,
        task_id => Execution#execution.task_id,
        attempt => Execution#execution.attempt,
        status => Execution#execution.status,
        adapter => Execution#execution.adapter,
        model => Execution#execution.model,
        runtime => Execution#execution.runtime,
        location => sanitize_location(Execution#execution.location),
        queued_at => Execution#execution.queued_at,
        started_at => Execution#execution.started_at,
        heartbeat_at => Execution#execution.heartbeat_at,
        finished_at => Execution#execution.finished_at,
        duration_ms => Execution#execution.duration_ms,
        exit_status => Execution#execution.exit_status,
        timed_out => Execution#execution.timed_out,
        cancellation => Execution#execution.cancellation,
        branch => Execution#execution.branch,
        worktree => Execution#execution.worktree,
        base_commit => Execution#execution.base_commit,
        commit_sha => Execution#execution.commit_sha,
        changed_files => Execution#execution.changed_files,
        log_ref => Execution#execution.log_ref,
        output => Execution#execution.output,
        token_usage => Execution#execution.token_usage,
        cost => Execution#execution.cost,
        result => Execution#execution.result
    }.

merge_map(Merge) ->
    #{
        task_id => Merge#merge.task_id,
        status => Merge#merge.status,
        source_branch => Merge#merge.source_branch,
        target_branch => Merge#merge.target_branch,
        commit_sha => Merge#merge.commit_sha,
        approved_by => Merge#merge.approved_by,
        result => Merge#merge.result,
        at => Merge#merge.at
    }.

event_map(Event) ->
    #{
        id => Event#event.id,
        project_id => Event#event.project_id,
        task_id => Event#event.task_id,
        type => Event#event.type,
        payload => Event#event.payload,
        at => Event#event.at
    }.

project_runtime(ProjectId) ->
    Runtime = project_runtime_status(ProjectId),
    case loom_code_store:get(projects, ProjectId) of
        {ok, #project{status = failed, acceptance = #{status := interrupted}}} -> Runtime#{reconciliation_required => true};
        _ -> Runtime
    end.

project_runtime_status(ProjectId) ->
    case whereis(loom_code_project_sup_sup) of
        undefined -> runtime_empty();
        _Pid ->
            case loom_code_project_sup_sup:project_pid(ProjectId) of
                {ok, ProjectSup} ->
                    SchedulerStatus = child_status(ProjectSup, loom_code_scheduler, fun loom_code_scheduler:status/1),
                    MergeStatus = child_status(ProjectSup, loom_merge_coordinator, fun loom_merge_coordinator:status/1),
                    #{
                        pending => pending_map(maps:get(pending, SchedulerStatus, #{})),
                        active_tasks => active_task_ids(maps:get(workers, SchedulerStatus, #{})),
                        validating_tasks => active_task_ids(maps:get(validations, SchedulerStatus, #{})),
                        pending_approval => maps:keys(maps:get(pending_approval, MergeStatus, #{}))
                    };
                {error, not_found} -> runtime_empty()
            end
    end.

runtime_empty() -> #{pending => #{}, active_tasks => [], validating_tasks => [], pending_approval => []}.

child_status(ProjectSup, ChildId, Fun) ->
    case find_child(ProjectSup, ChildId) of
        {ok, Pid} ->
            try Fun(Pid) of
                Status when is_map(Status) -> Status;
                _ -> #{}
            catch _:_ -> #{}
            end;
        {error, _} -> #{}
    end.

pending_map(Pending) ->
    maps:map(fun(_TaskId, Entry) ->
        case maps:get(denied, Entry, undefined) of
            undefined -> #{kind => capacity_queue, queued_at => maps:get(queued_at, Entry, undefined)};
            Reason -> #{kind => capacity_denied, reason => Reason, queued_at => maps:get(queued_at, Entry, undefined)}
        end
    end, Pending).

active_task_ids(Entries) ->
    [maps:get(task_id, Entry) || Entry <- maps:values(Entries), maps:is_key(task_id, Entry)].

capacity_map() ->
    case whereis(loom_code_capacity_manager) of
        undefined -> #{status => unavailable, max_workers => 0, active_count => 0, queued => 0, costs => #{}};
        _Pid ->
            try loom_code_capacity_manager:status() of
                Raw -> #{
                    status => available,
                    max_workers => maps:get(max_workers, Raw, 0),
                    active_count => map_size(maps:get(active, Raw, #{})),
                    active => [capacity_request_map(Request) || Request <- maps:values(maps:get(active, Raw, #{}))],
                    queued => maps:get(queued, Raw, 0),
                    costs => maps:get(costs, Raw, #{}),
                    global_budget => maps:get(global_budget, Raw, infinity),
                    project_budgets => maps:get(project_budgets, Raw, #{})
                }
            catch _:_ -> #{status => unavailable, max_workers => 0, active_count => 0, queued => 0, costs => #{}}
            end
    end.

capacity_request_map(Request) ->
    maps:with([project_id, task_id, requester, priority], Request).

acceptance_actions(#project{status = evaluating}) -> [abandon];
acceptance_actions(#project{status = escalated_for_human_review, acceptance = A}) ->
    case maps:get(round, A, 0) < maps:get(max_rounds, A, 0) of
        true -> [retry, abandon];
        false -> [abandon]
    end;
acceptance_actions(_) -> [].

acceptance_attention(#project{status = failed, id = Id, acceptance = #{status := interrupted}}) ->
    [#{severity => critical, type => objective_acceptance, project_id => Id,
        title => <<"Project interrupted">>, message => <<"Project stopped after a restart; repository and execution reconciliation required">>,
        actions => []}];
acceptance_attention(Project = #project{status = escalated_for_human_review, acceptance = A}) ->
    [#{severity => critical, type => objective_acceptance, project_id => Project#project.id,
        title => <<"Objective acceptance">>,
        message => iolist_to_binary(io_lib:format("Objective needs operator review: ~0p", [maps:get(reason, A, unknown)])),
        actions => acceptance_actions(Project)}];
acceptance_attention(_) -> [].

attention(_, #{reconciliation_required := true}) -> [];
attention(Tasks, Runtime) ->
    lists:filtermap(fun(Task) -> attention_item(Task, Runtime) end, Tasks).

escalation_message(#task{repair_history = History}) ->
    case last(History) of
        #{status := escalated, reason := Reason} ->
            <<"Repair needs operator review: ", (iolist_to_binary(io_lib:format("~0p", [Reason])))/binary>>;
        _ -> <<"Retry policy exhausted">>
    end.

attention_item(Task = #task{id = TaskId, project_id = ProjectId}, Runtime) ->
    PendingApproval = lists:member(TaskId, maps:get(pending_approval, Runtime, [])),
    case {Task#task.status, PendingApproval} of
        {waiting_for_context, _} ->
            {true, #{severity => warning, type => context_required, project_id => ProjectId, task_id => TaskId,
                title => Task#task.title, message => <<"Clarification required: use loom requests and loom answer">>, actions => [cancel]}};
        {escalated_for_human_review, _} ->
            {true, #{severity => critical, type => escalation, project_id => ProjectId, task_id => TaskId,
                title => Task#task.title, message => escalation_message(Task), actions => [retry, abandon]}};
        {failed, _} ->
            {true, #{severity => error, type => task_failed, project_id => ProjectId, task_id => TaskId,
                title => Task#task.title, message => <<"Task failed">>, actions => []}};
        {completed, true} ->
            {true, #{severity => warning, type => merge_approval, project_id => ProjectId, task_id => TaskId,
                title => Task#task.title, message => <<"Merge approval required">>, actions => [approve]}};
        _ -> false
    end.

recent_events(ProjectId, Limit) ->
    lists:sublist(lists:reverse([event_map(Event) || Event <- loom_code_store:list_events(ProjectId)]), Limit).

recent_global_events(Projects, Limit) ->
    Events = lists:append([loom_code_store:list_events(Project#project.id) || Project <- Projects]),
    Sorted = lists:sort(fun(A, B) -> A#event.id >= B#event.id end, Events),
    lists:sublist([event_map(Event) || Event <- Sorted], Limit).

state_counts(Tasks) ->
    lists:foldl(fun(Task, Acc) ->
        Status = Task#task.status,
        maps:update_with(Status, fun(Count) -> Count + 1 end, 1, Acc)
    end, #{}, Tasks).

execution_newer(A, B) ->
    safe_number(maps:get(queued_at, A, 0)) >= safe_number(maps:get(queued_at, B, 0)).

execution_record_newer(A, B) ->
    safe_number(A#execution.queued_at) >= safe_number(B#execution.queued_at).

sanitize_location(Location) when is_map(Location) ->
    maps:map(fun
        (_Key, Pid) when is_pid(Pid) -> iolist_to_binary(io_lib:format("~p", [Pid]));
        (_Key, Value) -> Value
    end, Location);
sanitize_location(_) -> #{}.

last([]) -> undefined;
last(Items) -> lists:last(Items).

safe_number(Value) when is_integer(Value); is_float(Value) -> Value;
safe_number(_) -> 0.

find_child(Sup, Id) ->
    case lists:keyfind(Id, 1, supervisor:which_children(Sup)) of
        {Id, Pid, _, _} when is_pid(Pid) -> {ok, Pid};
        _ -> {error, not_found}
    end.
