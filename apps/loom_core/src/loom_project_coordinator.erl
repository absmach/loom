%% Owns a Project's task graph (PRD §11 lifecycle, §21 OTP tree). Spawns one
%% loom_task per task under the sibling TaskSupervisor, tracks each task's
%% latest status via async {task_status, TaskId, Status} messages, and
%% resolves dependencies. Projects without merging gate on completed tasks;
%% merge-enabled projects gate on integrated tasks so dependent work starts
%% from the updated target branch. Project completion can likewise be owned
%% by this process or explicitly handed off to the Merge Coordinator.
-module(loom_project_coordinator).

-behaviour(gen_server).

-include_lib("loom_store/include/loom_store.hrl").

-export([
    start_link/3,
    start_link/4,
    get_status/1,
    get_task_pid/2,
    subscribe/2,
    complete_project/1,
    apply_repair/4,
    acceptance_result/3,
    resolve_acceptance/4,
    mark_task_integrated/2,
    needs_restart_reconciliation/1
]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-record(state, {
    project_sup,
    options = #{},
    project :: #project{},
    task_sup,
    repair_config = false,
    acceptance_config = false,
    acceptance_added = 0,
    added_tasks = 0,
    task_pids :: #{term() => pid()},
    task_status :: #{term() => atom()},
    task_deps :: #{term() => [term()]},
    subscribers = [] :: [pid()],
    auto_complete = true :: boolean(),
    dependency_gate = completed :: completed | integrated,
    integrated = #{} :: map()
}).

start_link(ProjectSupPid, Project, Tasks) ->
    start_link(ProjectSupPid, Project, Tasks, #{}).

start_link(ProjectSupPid, Project, Tasks, Options) ->
    gen_server:start_link(?MODULE, {ProjectSupPid, Project, Tasks, Options}, []).

%% Returns #{project => #project{}, task_status => #{TaskId => Status}, task_pids => #{TaskId => pid()}}
get_status(Pid) -> gen_server:call(Pid, get_status).

get_task_pid(Pid, TaskId) ->
    #{task_pids := Pids} = get_status(Pid),
    maps:get(TaskId, Pids).

subscribe(Pid, Subscriber) ->
    gen_server:call(Pid, {subscribe, Subscriber}).

complete_project(Pid) ->
    gen_server:call(Pid, complete_project).

apply_repair(Pid, TaskId, Version, Plan) ->
    gen_server:call(Pid, {apply_repair, TaskId, Version, Plan}, 30000).

acceptance_result(Pid, Round, Result) -> gen_server:call(Pid, {acceptance_result, Round, Result}, 30000).
resolve_acceptance(Pid, Round, Action, Actor) -> gen_server:call(Pid, {resolve_acceptance, Round, Action, Actor}).

mark_task_integrated(Pid, TaskId) ->
    gen_server:call(Pid, {task_integrated, TaskId}).

init({ProjectSupPid, Project0, Tasks, Options}) ->
    Config = maps:get(acceptance_planner, Options, false),
    {Project, BootstrapTasks, Event} = initialize_project(Options, Project0, Tasks, Config),
    ok = loom_store:put(loom_services:store(Options), projects, Project),
    case Event of
        none -> ok;
        project_created -> log_event(Options, Project#project.id, undefined, project_created, #{});
        project_restart_reconciled ->
            %% Individual escalations already self-notify (loom_task's own
            %% maybe_notify/2 fires for a task resumed straight into
            %% escalated_for_human_review, same as a fresh one). This is
            %% audit trail only: the project itself just resumes, it isn't
            %% stopping, so it doesn't need a separate notification.
            log_event(Options, Project#project.id, undefined, Event, #{});
        _ ->
            %% project_restart_interrupted: reconciliation itself failed
            %% (see reconcile_project/1's catch), the one remaining halt path.
            log_event(Options, Project#project.id, undefined, Event, maps:without([history], Project#project.acceptance)),
            ok = loom_services:publish(Options, Event, Project#project.id, undefined)
    end,
    %% Deferred: looking up the sibling TaskSupervisor via
    %% supervisor:which_children/1 must NOT happen synchronously in init/1.
    %% This child is being started BY ProjectSupPid's own init_children
    %% sequence, which is itself blocked waiting for our start_link to ack —
    %% calling back into it here would deadlock. Ack first (return from
    %% init/1), then bootstrap once we're in the normal message loop.
    self() ! {bootstrap, ProjectSupPid, BootstrapTasks},
    %% For a genuinely fresh project these are both empty and sum to 0, so
    %% one code path covers fresh and resumed alike. For a resumed one, they
    %% must be reconstructed from durable history rather than left at 0:
    %% otherwise a restart would silently grant a fresh max_added_tasks
    %% budget on top of whatever repair/acceptance follow-ups were already
    %% added in earlier rounds.
    RepairHistories = [Task#task.repair_history || TaskSpec <- BootstrapTasks, Task <- [unwrap_task(TaskSpec)]],
    State = #state{
        options = Options,
        project_sup = ProjectSupPid,
        project = Project,
        acceptance_config = maps:get(acceptance_planner, Options, false),
        repair_config = maps:get(repair_planner, Options, false),
        added_tasks = count_added_tasks(lists:append(RepairHistories)),
        acceptance_added = count_added_tasks(maps:get(history, Project#project.acceptance, [])),
        task_pids = #{},
        task_status = case loom_workflow:metadata(Project) of
            #{statuses := StoredStatuses} -> StoredStatuses; _ -> #{} end,
        task_deps = #{},
        auto_complete = maps:get(auto_complete, Options, true),
        dependency_gate = maps:get(dependency_gate, Options, completed),
        %% `dependency_gate => integrated` is not a rare opt-in: loom_project_sup
        %% sets it automatically whenever merge_enabled is true, i.e. for
        %% essentially every real project. Leaving `integrated` at its default
        %% #{} on every restart would permanently strand a dependent of an
        %% already-merged task in waiting_dependencies -- nothing else will
        %% ever call mark_task_integrated/2 for a task that isn't merged again.
        integrated = reconcile_integrated(Options, Project#project.id)
    },
    case loom_workflow:metadata(Project) of
        #{deadline := Deadline} -> erlang:send_after(max(0, Deadline - erlang:system_time(millisecond)), self(), workflow_deadline);
        _ -> ok
    end,
    {ok, State}.

reconcile_integrated(Services, ProjectId) ->
    Completed = loom_store:list_by(loom_services:store(Services), merges,
        fun(M) -> M#merge.project_id =:= ProjectId andalso M#merge.status =:= completed end),
    maps:from_list([{M#merge.task_id, true} || M <- Completed]).

%% Both loom_task's repair_history entries (from install_plan/6) and
%% #project.acceptance's history entries (from apply_acceptance/3's followup
%% branch) record `added_tasks => [TaskId, ...]` on the entry that actually
%% added tasks; other entries (escalated/requested repair steps, non-followup
%% acceptance outcomes) have no such key and default to [], contributing 0.
count_added_tasks(HistoryEntries) ->
    lists:sum([length(maps:get(added_tasks, Entry, [])) || Entry <- HistoryEntries]).

initialize_project(#{profile := embedded} = Services, Project, Tasks, _Config) ->
    Store = loom_services:store(Services),
    case loom_store:get(Store, projects, Project#project.id) of
        {ok, Stored} -> loom_workflow:recover(Stored, Services);
        _ -> {loom_workflow:save(Project, #{}, Services, workflow_submitted, #{}), Tasks, none}
    end;
initialize_project(Services, Project, Tasks, Config) ->
    %% A one_for_all restart receives the original child specification. Replaying
    %% it would erase execution, validation, review, and (when enabled) assessment
    %% history. Every project has a store record to detect a restart against.
    case loom_store:get(loom_services:store(Services), projects, Project#project.id) of
        {ok, Stored = #project{status = Status}} when Status =:= completed; Status =:= failed ->
            {Stored, [], none};
        {ok, Stored} ->
            %% Acceptance-enabled or not: a project's assessor is read-only
            %% until its result is applied through the single, round-checked
            %% acceptance_result/3 step, so an in-flight round left nothing
            %% uncertain to reconcile beyond what reconcile_project/1 already
            %% handles per task. loom_acceptance_coordinator:start_next/1
            %% already redispatches any project it finds `evaluating` — that
            %% is its normal, non-restart-specific "is there a round to run"
            %% check — so leaving the stored status/round alone here is
            %% sufficient; no acceptance-specific code is needed.
            reconcile_project(Services, Stored);
        {error, not_found} ->
            {new_project(Project, Config), Tasks, project_created}
    end.

%% Resumes every stored task individually instead of halting the whole
%% project: loom_task_reconciliation decides, per task, whether it's safe to
%% resume verbatim or needs to escalate (only `running` tasks ever need the
%% escalate path — see that module). Both outcomes start via loom_task's
%% {resume, Task} path, which enters the task directly at its (possibly
%% adjusted) status rather than forcing it back through created ->
%% waiting_dependencies like a fresh submission.
reconcile_project(Services, Stored) ->
    try
        ProjectId = Stored#project.id,
        StoredTasks = loom_store:list_by(loom_services:store(Services), tasks, fun(T) -> T#task.project_id =:= ProjectId end),
        ResumeSpecs = [reconcile_task(Services, ProjectId, Task) || Task <- StoredTasks],
        %% Stored's own status is left exactly as found -- `active`,
        %% `evaluating`, or `escalated_for_human_review` -- rather than
        %% forced: loom_acceptance_coordinator's start_next/1 only
        %% redispatches a project it finds `evaluating`, and an operator's
        %% resolve_acceptance retry/abandon only applies to one it finds
        %% `escalated_for_human_review`. Forcing either back to `active`
        %% would silently strand both.
        {Stored, ResumeSpecs, project_restart_reconciled}
    catch
        %% Reconciliation itself failing (store error, corrupt record) is
        %% exactly the kind of uncertainty that must not be silently treated
        %% as safe: fall back to the same halt-and-preserve outcome a
        %% one_for_all restart already used before task-level reconciliation
        %% existed, rather than leaving a half-built, possibly-stuck project
        %% in whatever status it was found in.
        _:_ -> interrupted(Stored, project_restart_requires_reconciliation, project_restart_interrupted)
    end.

reconcile_task(Services, ProjectId, Task) ->
    case loom_task_reconciliation:reconcile(Task) of
        {resume, ResumedTask} -> {resume, ResumedTask};
        {escalate, EscalatedTask, Reason} ->
            log_task_restart_escalation(Services, ProjectId, EscalatedTask#task.id, Reason),
            {resume, EscalatedTask}
    end.

log_task_restart_escalation(Services, ProjectId, TaskId, Reason) ->
    _ = loom_store:append_event(loom_services:store(Services), #event{
        id = loom_store:next_event_id(loom_services:store(Services)),
        project_id = ProjectId,
        task_id = TaskId,
        type = task_restart_escalated,
        payload = #{reason => Reason},
        at = erlang:system_time(second)
    }),
    ok.

%% Every project record carries an `acceptance` map (default status `disabled`);
%% a project without acceptance enabled reuses its status/reason/history fields
%% to record this interruption too, rather than adding a parallel field for what
%% is otherwise an identical "stopped for reconciliation" shape.
interrupted(Stored, Reason, Event) ->
    Acceptance = Stored#project.acceptance,
    Entry = #{status => interrupted, reason => Reason, round => maps:get(round, Acceptance, 0),
              at => erlang:system_time(second)},
    Updated = Acceptance#{status => interrupted, reason => Reason,
        history => maps:get(history, Acceptance, []) ++ [Entry]},
    {Stored#project{status = failed, acceptance = Updated}, [], Event}.

%% Does this stored project need its supervisor tree reconstructed — at node
%% boot from durable storage, or anywhere else a caller wants to distinguish
%% "still needs attention" from "genuinely done"? A non-terminal project
%% always does. A `failed` project only does when that specific status was
%% produced by interrupted/3 above (an unresolved restart, not an ordinary
%% workflow failure): otherwise every failed project in history would need a
%% live process forever, for no benefit — status/history reads already work
%% directly from the store without one; only operator actions like
%% resolve_acceptance need the project to be a supervised child.
needs_restart_reconciliation(#project{status = Status, planning_context = #{workflow := _}}) ->
    lists:member(Status, [active, cancelling]);
needs_restart_reconciliation(#project{status = completed}) ->
    false;
needs_restart_reconciliation(#project{status = failed, acceptance = Acceptance}) ->
    %% acceptance_restart_requires_reconciliation is no longer produced --
    %% every project now reconciles through the same path, retiring the
    %% acceptance-specific reason -- but is still matched here so a project
    %% already left in that state by an older build stays reachable.
    maps:get(status, Acceptance, undefined) =:= interrupted andalso
        lists:member(maps:get(reason, Acceptance, undefined), [
            acceptance_restart_requires_reconciliation,
            project_restart_requires_reconciliation
        ]);
needs_restart_reconciliation(#project{}) ->
    true.

new_project(Project, false) -> Project;
new_project(Project, Config) ->
    Project#project{acceptance = (Project#project.acceptance)#{status => pending,
        max_rounds => maps:get(max_rounds, Config, 3),
        max_added_tasks => maps:get(max_added_tasks, Config, 20)}}.

handle_call({workflow_command, Type, Context, Command}, _, State = #state{options = #{profile := embedded}}) ->
    case loom_workflow:prepare_command(Type, State#state.project, Context, Command, State#state.options) of
        {ok, Reply, _, replay} -> {reply, {ok, Reply}, State};
        {ok, Reply, Project, Action} ->
            case Action of
                {gate, Id, Decision} ->
                    case gen_statem:call(maps:get(Id, State#state.task_pids), {gate_decision, Decision}) of
                        ok ->
                            Status = case Decision of approve -> completed; reject -> rejected end,
                            Statuses = (State#state.task_status)#{Id => Status},
                            Updated = loom_workflow:save(Project, Statuses, State#state.options,
                                workflow_gate_decided, #{<<"gate_id">> => maps:get(gate_id, Command),
                                    <<"command_id">> => maps:get(command_id, Command), <<"decision">> => atom_to_binary(Decision)}),
                            Next = workflow_status(Updated, Statuses, State),
                            {reply, {ok, Reply}, Next};
                        _ -> {reply, loom_workflow:error_result(gate_not_waiting), State}
                    end;
                stop ->
                    {reply, {ok, Reply}, stop_workflow(State#state{project = Project}, cancelled, <<"operator_request">>)}
            end;
        Error -> {reply, Error, State}
    end;
handle_call(get_status, _From, State = #state{project = Project, task_status = Statuses, task_pids = Pids}) ->
    {reply, #{project => Project, task_status => Statuses, task_pids => Pids, task_deps => State#state.task_deps}, State};
handle_call({subscribe, Subscriber}, _From, State) ->
    _ = monitor(process, Subscriber),
    {reply, ok, State#state{subscribers = lists:usort([Subscriber | State#state.subscribers])}};
handle_call(complete_project, _From, State) ->
    %% Merge completion must use the current graph, including newly added work.
    Complete = dependencies_satisfied(maps:keys(State#state.task_pids), State),
    Next = case Complete andalso map_size(State#state.task_pids) > 0 of
        true -> finish_graph(State); false -> State
    end,
    {reply, ok, Next};
handle_call({acceptance_result, Round, Result}, _From, State) ->
    {Reply, Next} = finish_acceptance(Round, Result, State),
    {reply, Reply, Next};
handle_call({resolve_acceptance, Round, Action, Actor}, _From, State) ->
    {Reply, Next} = resolve_acceptance_action(Round, Action, Actor, State),
    {reply, Reply, Next};
handle_call({apply_repair, TaskId, Version, Plan}, _From, State) ->
    {Reply, Next} = apply_plan(TaskId, Version, Plan, State),
    {reply, Reply, Next};
handle_call({task_integrated, TaskId}, _From, State) ->
    State1 = State#state{integrated = maps:put(TaskId, true, State#state.integrated)},
    {reply, ok, evaluate_readiness(State1)};
handle_call(_Msg, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Msg, State) -> {noreply, State}.

handle_info({bootstrap, ProjectSupPid, Tasks}, State) ->
    %% Tasks is either bare #task{} (a fresh submission, started via
    %% loom_task's {new, ...} path) or {resume, #task{}} (restart
    %% reconciliation, started directly at its own persisted/adjusted
    %% status) -- see loom_project_coordinator:reconcile_project/1 and
    %% loom_task:start_link/2.
    TaskSupPid = find_sibling(ProjectSupPid, loom_task_sup),
    TaskPids = lists:foldl(
        fun(TaskSpec, Acc) ->
            Task = unwrap_task(TaskSpec),
            Policy = (Task#task.retry_policy)#{automatic_repair => State#state.repair_config =/= false},
            StartArg = rewrap_task(TaskSpec, Task#task{retry_policy = Policy}),
            {ok, Pid} = loom_task_sup:start_task(TaskSupPid, StartArg, self(), State#state.options),
            maps:put(Task#task.id, Pid, Acc)
        end,
        #{},
        Tasks
    ),
    TaskDeps = maps:from_list([{Task#task.id, Task#task.dependencies}
        || TaskSpec <- Tasks, Task <- [unwrap_task(TaskSpec)]]),
    self() ! evaluate_readiness,
    {noreply, State#state{task_sup = TaskSupPid, task_pids = TaskPids, task_deps = TaskDeps}};
handle_info(workflow_deadline, State = #state{project = #project{status = active}, options = #{profile := embedded}}) ->
    {noreply, stop_workflow(State, failed, <<"deadline_exceeded">>)};
handle_info({task_status, TaskId, Status}, State = #state{options = #{profile := embedded}}) ->
    case maps:get(TaskId, State#state.task_status, undefined) of
        Status -> {noreply, State};
        _ ->
            Statuses = (State#state.task_status)#{TaskId => Status},
            Next = workflow_status(State#state.project, Statuses, State),
            lists:foreach(fun(Pid) -> Pid ! {task_status, TaskId, Status} end, State#state.subscribers),
            {noreply, Next}
    end;
handle_info({task_status, TaskId, Status}, State) ->
    lists:foreach(fun(Pid) -> Pid ! {task_status, TaskId, Status} end, State#state.subscribers),
    State1 = State#state{task_status = maps:put(TaskId, Status, State#state.task_status)},
    State2 = maybe_complete_project(State1),
    State3 = evaluate_readiness(State2),
    {noreply, State3};
handle_info({'DOWN', _Ref, process, Pid, _Reason}, State) ->
    {noreply, State#state{subscribers = lists:delete(Pid, State#state.subscribers)}};
handle_info(evaluate_readiness, State) ->
    {noreply, evaluate_readiness(State)};
handle_info(_Msg, State) ->
    {noreply, State}.

%% ---------------------------------------------------------------------
%% Internal
%% ---------------------------------------------------------------------

find_sibling(SupPid, ChildId) ->
    {value, {_, Pid, _, _}} = lists:search(
        fun({Id, _, _, _}) -> Id =:= ChildId end,
        supervisor:which_children(SupPid)
    ),
    Pid.

unwrap_task({resume, Task = #task{}}) -> Task;
unwrap_task(Task = #task{}) -> Task.

rewrap_task({resume, _}, Task) -> {resume, Task};
rewrap_task(#task{}, Task) -> Task.

%% Uses the current dependency snapshot (updated when a repair plan is applied), not a
%% live round-trip to each loom_task process — calling back into a task
%% synchronously from this handler is unnecessary (deps are coordinator-owned) and, if
%% it raced a task's own outbound message during enter-processing, was
%% observed to wedge the coordinator's single process indefinitely.
evaluate_readiness(State = #state{project = #project{status = Status}}) when Status =/= active -> State;
evaluate_readiness(State = #state{task_pids = Pids, task_status = Statuses, task_deps = Deps}) ->
    maps:foreach(
        fun(TaskId, Pid) ->
            case maps:get(TaskId, Statuses, undefined) of
                waiting_dependencies ->
                    TaskDeps = maps:get(TaskId, Deps, []),
                    case dependencies_satisfied(TaskDeps, State) of
                        true -> mark_workflow_ready(TaskId, Pid, State);
                        false -> ok
                    end;
                _ ->
                    ok
            end
        end,
        Pids
    ),
    State.

dependencies_satisfied(TaskDeps, #state{dependency_gate = completed, task_status = Statuses}) ->
    lists:all(fun(Dep) -> maps:get(Dep, Statuses, undefined) =:= completed end, TaskDeps);
dependencies_satisfied(TaskDeps, #state{dependency_gate = integrated, integrated = Integrated}) ->
    lists:all(fun(Dep) -> maps:is_key(Dep, Integrated) end, TaskDeps).

maybe_complete_project(State = #state{auto_complete = false}) ->
    State;
maybe_complete_project(State = #state{project = Project, task_pids = Pids, task_status = Statuses}) ->
    AllCompleted =
        map_size(Pids) > 0 andalso
            lists:all(fun(TaskId) -> maps:get(TaskId, Statuses, undefined) =:= completed end, maps:keys(Pids)),
    case AllCompleted andalso Project#project.status =/= completed of
        true ->
            finish_graph(State);
        false ->
            State
    end.

mark_project_completed(State = #state{project = #project{status = completed}}) ->
    State;
mark_project_completed(State = #state{project = Project}) ->
    Project1 = Project#project{status = completed},
    ok = loom_store:put(loom_services:store(State#state.options), projects, Project1),
    log_event(State#state.options, Project1#project.id, undefined, project_completed, #{}),
    ok = loom_services:publish(State#state.options, project_completed, Project1#project.id, undefined),
    lists:foreach(fun(Sub) -> Sub ! {project_status, completed, maps:get(round, Project1#project.acceptance, 0)} end,
                  State#state.subscribers),
    State#state{project = Project1}.

log_event(Services, ProjectId, TaskId, Type, Payload) ->
    Event = #event{
        id = loom_store:next_event_id(loom_services:store(Services)),
        project_id = ProjectId,
        task_id = TaskId,
        type = Type,
        payload = Payload,
        at = erlang:system_time(second)
    },
    ok = loom_store:append_event(loom_services:store(Services), Event).

%% All graph edits serialize here. Tasks never call this process synchronously.
%% Readiness is emitted only after all records, processes and dependency maps exist.
apply_plan(TaskId, Version, Plan, State = #state{project = Project, repair_config = Config}) ->
    case {Config, Project#project.status, maps:find(TaskId, State#state.task_pids)} of
        {C, active, {ok, Pid}} when is_map(C) ->
            Task = loom_task:get_task(Pid),
            case Task#task.status =:= waiting_for_repair andalso length(Task#task.repair_history) =:= Version of
                false -> {{error, stale_task_state}, State};
                true ->
                    Existing = [loom_task:get_task(P) || P <- maps:values(State#state.task_pids)],
                    Remaining = maps:get(max_added_tasks, C, 20) - State#state.added_tasks,
                    case loom_repair:revise(Task, Existing, Plan, Remaining) of
                        {ok, Added, Changed} -> install_plan(Pid, Version, Plan, Added, Changed, State);
                        Error -> {Error, State}
                    end
            end;
        _ -> {{error, repair_unavailable}, State}
    end.

install_plan(Pid, Version, Plan, Added, Changed, State) ->
    Source = loom_task:get_task(Pid),
    Entry = (maps:remove(tasks, Plan))#{added_tasks => [T#task.id || T <- Added],
        dependency_changes => maps:from_list([{T#task.id, T#task.dependencies} || T <- Changed]),
        at => erlang:system_time(second)},
    case loom_task:apply_repair(Pid, Version, Entry) of
        ok ->
            %% The source is now waiting; queued status notifications cannot be
            %% processed until installation returns. Existing consumers depend on it.
            lists:foreach(fun(T) ->
                ok = loom_task:update_dependencies(maps:get(T#task.id, State#state.task_pids), T#task.dependencies)
            end, Changed),
            Pids = lists:foldl(fun(T, Acc) ->
                {ok, NewPid} = loom_task_sup:start_task(State#state.task_sup, T, self(), State#state.options),
                maps:put(T#task.id, NewPid, Acc)
            end, State#state.task_pids, Added),
            Deps = lists:foldl(fun(T, Acc) -> maps:put(T#task.id, T#task.dependencies, Acc) end,
                              State#state.task_deps, Added ++ Changed),
            Next = State#state{task_pids = Pids, task_deps = Deps,
                               added_tasks = State#state.added_tasks + length(Added)},
            log_event(State#state.options, (State#state.project)#project.id, Source#task.id, repair_plan_applied, Entry),
            lists:foreach(fun(Sub) -> Sub ! {task_graph_changed, Deps} end, State#state.subscribers),
            {ok, Next};
        Error -> {Error, State}
    end.

%% Completion funnels through this gate even when requested by a stale merge snapshot.
finish_graph(State = #state{acceptance_config = false}) -> mark_project_completed(State);
finish_graph(State = #state{project = #project{status = active}}) -> begin_acceptance(State);
finish_graph(State) -> State.

begin_acceptance(State = #state{project = Project, acceptance_config = Config}) ->
    Acceptance = Project#project.acceptance,
    Round = maps:get(round, Acceptance, 0),
    case Round < maps:get(max_rounds, Config, 3) of
        true -> save_acceptance(evaluating, (maps:remove(reason, Acceptance))#{status => evaluating, round => Round + 1},
                                objective_acceptance_started, State);
        false -> acceptance_escalated(acceptance_round_limit, #{}, State)
    end.

save_acceptance(Status, Acceptance, Event, State = #state{project = Project}) ->
    P = Project#project{status = Status, acceptance = Acceptance},
    ok = loom_store:put(loom_services:store(State#state.options), projects, P),
    log_event(State#state.options, P#project.id, undefined, Event, maps:without([history], Acceptance)),
    lists:foreach(fun(Sub) -> Sub ! {project_status, Status, maps:get(round, Acceptance)} end, State#state.subscribers),
    State#state{project = P}.

acceptance_escalated(Reason, Details, State = #state{project = Project}) ->
    A = Project#project.acceptance,
    Entry = Details#{status => escalated, reason => loom_repair:bounded(Reason),
                     round => maps:get(round, A), at => erlang:system_time(second)},
    Next = save_acceptance(escalated_for_human_review,
        A#{status => escalated, reason => maps:get(reason, Entry), history => maps:get(history, A) ++ [Entry]},
        objective_acceptance_escalated, State),
    ok = loom_services:publish(State#state.options, objective_acceptance_escalated, Project#project.id, undefined),
    Next.

finish_acceptance(Round, Result, State = #state{project = Project}) ->
    A = Project#project.acceptance,
    case Project#project.status =:= evaluating andalso maps:get(round, A) =:= Round of
        false -> {{error, stale_acceptance_round}, State};
        true ->
            case Result of
                {error, Reason} -> {ok, acceptance_escalated(Reason, #{}, State)};
                {assessment, Raw, Snapshot, EvidenceIds} ->
                    Criteria = (Project#project.objective_document)#objective_document.acceptance_criteria,
                    Current = loom_repository_context:current(Snapshot),
                    case {Current, loom_acceptance:normalize(Raw, length(Criteria), EvidenceIds)} of
                        {ok, {ok, Decision}} -> apply_acceptance(Decision, Snapshot, State);
                        {{error, Reason}, _} -> {ok, acceptance_escalated(Reason, #{}, State)};
                        {_, {error, Reason}} -> {ok, acceptance_escalated(Reason, #{}, State)}
                    end;
                _ -> {ok, acceptance_escalated(invalid_acceptance_result, #{}, State)}
            end
    end.

apply_acceptance(Decision, Snapshot, State = #state{project = Project, acceptance_config = Config}) ->
    A = Project#project.acceptance,
    Revision = maps:get(baseline_revision, Snapshot),
    Entry = (maps:remove(tasks, Decision))#{round => maps:get(round, A),
        baseline_revision => Revision, at => erlang:system_time(second)},
    case maps:get(decision, Decision) of
        <<"operator">> -> {ok, acceptance_escalated(maps:get(reason, Decision), Entry, State)};
        <<"accepted">> ->
            Next = save_acceptance(evaluating,
                A#{status => accepted, reason => maps:get(reason, Decision), history => maps:get(history, A) ++ [Entry]},
                objective_accepted, State),
            {ok, mark_project_completed(Next)};
        <<"followup">> ->
            Planned = maps:get(tasks, Decision),
            case {maps:get(round, A) < maps:get(max_rounds, Config, 3),
                  State#state.acceptance_added + length(Planned) =< maps:get(max_added_tasks, Config, 20)} of
                {false, _} -> {ok, acceptance_escalated(acceptance_round_limit, Entry, State)};
                {_, false} -> {ok, acceptance_escalated(acceptance_task_limit, Entry, State)};
                {true, true} ->
                    Existing = [loom_task:get_task(P) || P <- maps:values(State#state.task_pids)],
                    case loom_acceptance:followups(Project, Existing, Planned, Revision) of
                        {ok, Added} ->
                            Pids = lists:foldl(fun(T, Acc) ->
                                {ok, Pid} = loom_task_sup:start_task(State#state.task_sup, T, self(), State#state.options),
                                maps:put(T#task.id, Pid, Acc)
                            end, State#state.task_pids, Added),
                            Deps = lists:foldl(fun(T, Acc) -> maps:put(T#task.id, T#task.dependencies, Acc) end,
                                              State#state.task_deps, Added),
                            Applied = Entry#{added_tasks => [T#task.id || T <- Added]},
                            Next = save_acceptance(active,
                                A#{status => followup, reason => maps:get(reason, Decision), history => maps:get(history, A) ++ [Applied]},
                                objective_followups_created, State#state{task_pids = Pids, task_deps = Deps,
                                    acceptance_added = State#state.acceptance_added + length(Added)}),
                            lists:foreach(fun(Sub) -> Sub ! {task_graph_changed, Deps} end, State#state.subscribers),
                            {ok, Next};
                        {error, Reason} -> {ok, acceptance_escalated(Reason, Entry, State)}
                    end
            end
    end.

resolve_acceptance_action(Round, Action, Actor, State = #state{project = Project, acceptance_config = Config}) ->
    A = Project#project.acceptance,
    ValidRound = maps:get(round, A) =:= Round andalso is_map(Config),
    case {ValidRound, Project#project.status, Action} of
        {true, escalated_for_human_review, retry} ->
            case Round < maps:get(max_rounds, Config, 3) of
                true ->
                    log_event(State#state.options, Project#project.id, undefined, objective_acceptance_resolved, #{actor => Actor, action => retry, round => Round}),
                    {ok, begin_acceptance(State)};
                false -> {{error, acceptance_round_limit}, State}
            end;
        {true, Status, abandon} when Status =:= evaluating; Status =:= escalated_for_human_review ->
            Entry = #{status => abandoned, round => Round, actor => Actor, at => erlang:system_time(second)},
            Next = save_acceptance(failed, A#{status => abandoned, history => maps:get(history, A) ++ [Entry]},
                                   objective_acceptance_abandoned, State),
            ok = loom_services:publish(State#state.options, objective_acceptance_abandoned, Project#project.id, undefined),
            {ok, Next};
        _ -> {{error, stale_acceptance_round}, State}
    end.

stop_workflow(State, Target, Reason) ->
    P = State#state.project, W = loom_workflow:metadata(P),
    Updated = P#project{status = cancelling, planning_context = #{workflow => W#{stop_target => Target}}},
    Saved = loom_workflow:save(Updated, State#state.task_status, State#state.options,
        workflow_stopping, #{<<"reason">> => Reason}),
    Next = State#state{project = Saved},
    cancel_workflow_tasks(Next), Next.
cancel_workflow_tasks(State) ->
    Scheduler = find_sibling(State#state.project_sup, loom_scheduler),
    gen_server:cast(Scheduler, {cancel_workflow, maps:keys(State#state.task_pids)}).

workflow_status(Project, Statuses, State) ->
    {Updated, Stop} = loom_workflow:sync(Project, Statuses, State#state.options),
    Next = State#state{project = Updated, task_status = Statuses},
    case Stop of true -> cancel_workflow_tasks(Next); false -> ok end,
    evaluate_readiness(Next).

mark_workflow_ready(Id, Pid, #state{project = P, options = #{profile := embedded} = Options}) ->
    case loom_workflow:step(P, Id) of
        #{kind := gate} ->
            case loom_workflow:gate(P, Id, Options) of
                {error, _} -> gen_statem:call(Pid, operation_denied);
                _ -> loom_task:mark_ready_async(Pid)
            end;
        _ -> loom_task:mark_ready_async(Pid)
    end;
mark_workflow_ready(_, Pid, _) -> loom_task:mark_ready_async(Pid).
