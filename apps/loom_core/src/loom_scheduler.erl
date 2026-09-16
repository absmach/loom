-module(loom_scheduler).

-behaviour(gen_server).

-include_lib("loom_store/include/loom_store.hrl").

-export([start_link/3, status/1, cancel/4]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-record(state, {
    project_sup,
    project,
    coordinator,
    options = #{},
    pending = #{},
    workers = #{},
    validations = #{},
    reconciling = #{}
}).

start_link(ProjectSup, Project, Options) ->
    gen_server:start_link(?MODULE, {ProjectSup, Project, Options}, []).

status(Pid) ->
    gen_server:call(Pid, status).

cancel(Pid, TaskId, Actor, Reason) ->
    gen_server:call(Pid, {cancel, TaskId, Actor, Reason}, infinity).

init({ProjectSup, Project, Options}) ->
    self() ! bootstrap,
    {ok, #state{project_sup = ProjectSup, project = Project, options = Options}}.

handle_call(status, _From, State) ->
    {reply, #{pending => State#state.pending, workers => State#state.workers,
              validations => State#state.validations, reconciling => State#state.reconciling}, State};
handle_call({cancel, TaskId, Actor, Reason}, _From, State) ->
    {Reply, State1} = cancel_task(TaskId, Actor, Reason, State),
    {reply, Reply, State1};
handle_call(_Message, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast({cancel_workflow, Ids}, State) ->
    Next = lists:foldl(fun(Id, Acc) -> {_, Updated} = cancel_task(Id, <<"engine">>, <<"workflow_stopping">>, Acc), Updated end, State, Ids),
    {noreply, Next};
handle_cast(_Message, State) ->
    {noreply, State}.

handle_info(bootstrap, State = #state{project_sup = ProjectSup, options = Options}) ->
    Coordinator = find_sibling(ProjectSup, loom_project_coordinator),
    State1 = State#state{coordinator = Coordinator},
    case maps:get(scheduler_enabled, Options, false) of
        true ->
            ok = loom_project_coordinator:subscribe(Coordinator, self()),
            #{task_status := Statuses} = loom_project_coordinator:get_status(Coordinator),
            %% A recovered task found already mid-validation must resume, not
            %% wait forever for a status transition that already happened.
            maps:foreach(fun
                (TaskId, ready) -> self() ! {task_status, TaskId, ready};
                (TaskId, validating) -> self() ! {task_status, TaskId, validating};
                (_, _) -> ok
            end, Statuses),
            {noreply, State1};
        false ->
            {noreply, State1}
    end;
handle_info({task_status, TaskId, ready}, State) ->
    {noreply, maybe_request_capacity(TaskId, State)};
handle_info({task_status, TaskId, validating}, State) ->
    {noreply, maybe_start_validation(TaskId, State)};
handle_info({capacity_granted, Ref, TaskId}, State) ->
    case maps:get(TaskId, State#state.pending, undefined) of
        #{ref := Ref, execution_id := ExecutionId} ->
            {noreply, dispatch(TaskId, Ref, ExecutionId, State)};
        _ ->
            %% Cancellation may race the grant message. Never resurrect a
            %% task that is no longer pending; return the granted lease.
            release_capacity(Ref, State),
            {noreply, State}
    end;
handle_info({capacity_denied, Ref, TaskId, Reason}, State) ->
    case maps:get(TaskId, State#state.pending, undefined) of
        #{ref := Ref, execution_id := Id} = Entry ->
            finish_execution(State#state.options, Id, denied, #{reason => Reason}),
            {noreply, capacity_denied(TaskId, maps:remove(ref, Entry), Reason, State)};
        _ -> {noreply, State}
    end;
handle_info({worker_completed, WorkerPid, Result}, State) ->
    {noreply, finish_worker(WorkerPid, Result, State)};
handle_info({validation_completed, ValidatorPid, Result}, State) ->
    {noreply, finish_validation(ValidatorPid, Result, State)};
handle_info({'DOWN', Monitor, process, Pid, Reason}, State) ->
    case maps:is_key(Pid, State#state.workers) of
        true -> {noreply, worker_down(Monitor, Pid, Reason, State)};
        false -> {noreply, validator_down(Monitor, Pid, Reason, State)}
    end;
handle_info({execution_guard_pid, ExecutionId, GuardPid}, State) ->
    {noreply, record_guard_pid(ExecutionId, GuardPid, State)};
handle_info({reconcile_check, Ref}, State) ->
    {noreply, reconcile_check(Ref, State)};
handle_info(_Message, State) ->
    {noreply, State}.

record_guard_pid(ExecutionId, GuardPid, State = #state{workers = Workers}) ->
    case find_worker_by_execution(ExecutionId, Workers) of
        {ok, WorkerPid, Entry} ->
            State#state{workers = maps:put(WorkerPid, Entry#{guard_pid => GuardPid}, Workers)};
        error ->
            State
    end.

find_worker_by_execution(ExecutionId, Workers) ->
    case [{Pid, E} || {Pid, E = #{execution_id := Id}} <- maps:to_list(Workers), Id =:= ExecutionId] of
        [{Pid, E} | _] -> {ok, Pid, E};
        [] -> error
    end.

maybe_request_capacity(TaskId, State = #state{options = #{profile := embedded}}) ->
    case workflow_active(State) of true -> request_capacity(TaskId, State); false -> State end;
maybe_request_capacity(TaskId, State) -> request_capacity(TaskId, State).
request_capacity(TaskId, State = #state{pending = Pending}) ->
    AlreadyRunning = lists:any(
        fun(#{task_id := RunningTaskId}) -> RunningTaskId =:= TaskId end,
        maps:values(State#state.workers)
    ),
    case maps:is_key(TaskId, Pending) orelse AlreadyRunning of
        true ->
            State;
        false ->
            TaskPid = loom_project_coordinator:get_task_pid(State#state.coordinator, TaskId),
            Task = loom_task:get_task(TaskPid),
            Execution = new_execution(Task, State),
            ok = loom_store:put(loom_services:store(State#state.options), executions, Execution),
            Capacity = maps:get(capacity_manager, State#state.options, loom_capacity_manager),
            Result = loom_services:capacity_call(Capacity, request, [
                Task#task.project_id,
                TaskId,
                (State#state.project)#project.requested_by,
                Task#task.priority,
                self()
            ]),
            case Result of
                {granted, Ref} -> dispatch(TaskId, Ref, Execution#execution.id, State);
                {queued, Ref} ->
                    Entry = #{ref => Ref, task_pid => TaskPid, execution_id => Execution#execution.id, queued_at => Execution#execution.queued_at},
                    State#state{pending = maps:put(TaskId, Entry, Pending)};
                {denied, Reason} ->
                    finish_execution(State#state.options, Execution#execution.id, denied, #{reason => Reason}),
                    Entry = #{denied => Reason, task_pid => TaskPid, execution_id => Execution#execution.id, queued_at => Execution#execution.queued_at},
                    capacity_denied(TaskId, Entry, Reason, State)
            end
    end.

dispatch(TaskId, Ref, ExecutionId0, State = #state{options = #{profile := embedded}}) ->
    case workflow_active(State) of
        true -> dispatch_active(TaskId, Ref, ExecutionId0, State);
        false ->
            release_capacity(Ref, State),
            finish_execution(State#state.options, ExecutionId0, cancelled, #{}),
            State#state{pending = maps:remove(TaskId, State#state.pending)}
    end;
dispatch(TaskId, Ref, ExecutionId0, State) -> dispatch_active(TaskId, Ref, ExecutionId0, State).
dispatch_active(TaskId, Ref, ExecutionId0, State) ->
    TaskPid = loom_project_coordinator:get_task_pid(State#state.coordinator, TaskId),
    Task = loom_task:get_task(TaskPid),
    ExecutionId = ensure_execution(ExecutionId0, Task, State),
    case prepare_task(Task, State) of
        {ok, PreparedTask} ->
            ok = loom_task:set_workspace(TaskPid, PreparedTask),
            ok = loom_task:start_running(TaskPid),
            case execution_package(PreparedTask, ExecutionId, State) of
                {error, InputError} ->
                    finish_execution(State#state.options, ExecutionId, failed, #{reason => InputError}),
                    ok = gen_statem:call(TaskPid, operation_denied),
                    release_capacity(Ref, State),
                    State#state{pending = maps:remove(TaskId, State#state.pending)};
                {Package, Adapter, WorkerOptions0} ->
                    WorkerOptions = execution_worker_options(WorkerOptions0, ExecutionId),
                    WorkerSup = worker_sup(State),
                    case start_worker(WorkerSup, Adapter, Package, WorkerOptions) of
                        {ok, WorkerPid} ->
                            mark_execution_running(ExecutionId, PreparedTask, WorkerPid, Adapter, WorkerOptions0),
                            Monitor = erlang:monitor(process, WorkerPid),
                            Entry = #{
                                ref => Ref,
                                task_id => TaskId,
                                task_pid => TaskPid,
                                execution_id => ExecutionId,
                                worker_pid => WorkerPid,
                                monitor => Monitor,
                                adapter => Adapter,
                                guard_pid => undefined,
                                started_at => erlang:system_time(millisecond)
                            },
                            Pending1 = maps:remove(TaskId, State#state.pending),
                            State#state{pending = Pending1, workers = maps:put(WorkerPid, Entry, State#state.workers)};
                        {error, Reason} ->
                            finish_execution(State#state.options, ExecutionId, failed, #{reason => {worker_start_failed, Reason}}),
                            fail_dispatch(TaskPid, Ref, {worker_start_failed, Reason}, State)
                    end
            end;
        {error, Reason} ->
            ok = loom_task:start_running(TaskPid),
            finish_execution(State#state.options, ExecutionId, failed, #{reason => {workspace_failed, Reason}}),
            fail_dispatch(TaskPid, Ref, {workspace_failed, Reason}, State)
    end.

prepare_task(Task, #state{options = #{profile := embedded}}) -> {ok, Task};
prepare_task(Task = #task{worktree = Worktree}, _State) when Worktree =/= undefined ->
    {ok, Task};
prepare_task(Task, State) ->
    RepoManager = find_sibling(State#state.project_sup, loom_repo_manager),
    loom_repo_manager:prepare_workspace(RepoManager, Task).

fail_dispatch(TaskPid, Ref, Reason, State) ->
    ok = loom_task:fail_running(TaskPid, Reason),
    release_capacity(Ref, State),
    State.

finish_worker(WorkerPid, Result, State = #state{workers = Workers}) ->
    case maps:take(WorkerPid, Workers) of
        error ->
            State;
        {#{ref := Ref, task_id := TaskId, task_pid := TaskPid, execution_id := ExecutionId,
           monitor := Monitor, guard_pid := GuardPid}, Workers1} ->
            _ = erlang:demonitor(Monitor, [flush]),
            case Result of
                {ok, ExecutionResult} ->
                    finish_execution(State#state.options, ExecutionId, execution_outcome(ExecutionResult), ExecutionResult),
                    maybe_report_cost(ExecutionResult, State),
                    ok = loom_task:complete_running(TaskPid, ExecutionResult);
                {error, Reason} ->
                    finish_execution(State#state.options, ExecutionId, failed, Reason),
                    maybe_report_cost(Reason, State),
                    ok = loom_task:fail_running(TaskPid, Reason)
            end,
            WorkerSup = worker_sup(State),
            _ = stop_worker(WorkerSup, WorkerPid),
            State1 = State#state{workers = Workers1},
            schedule_capacity_release(Ref, GuardPid, ExecutionId, TaskId, State1)
    end.

worker_down(Monitor, WorkerPid, Reason, State = #state{workers = Workers}) ->
    case maps:take(WorkerPid, Workers) of
        {#{monitor := Monitor, ref := Ref, task_id := TaskId, task_pid := TaskPid,
           execution_id := ExecutionId, guard_pid := GuardPid}, Workers1} ->
            Failure = #{reason => {worker_crashed, Reason}},
            finish_execution(State#state.options, ExecutionId, failed, Failure),
            _ = try loom_task:fail_running(TaskPid, {worker_crashed, Reason}) catch _:_ -> ok end,
            State1 = State#state{workers = Workers1},
            schedule_capacity_release(Ref, GuardPid, ExecutionId, TaskId, State1);
        _ -> State
    end.

maybe_start_validation(TaskId, State = #state{options = Options, validations = Validations}) ->
    Enabled = maps:get(validation_enabled, Options, false),
    AlreadyRunning = lists:any(
        fun(#{task_id := ValidatingTaskId}) -> ValidatingTaskId =:= TaskId end,
        maps:values(Validations)
    ),
    case Enabled andalso not AlreadyRunning of
        false -> State;
        true ->
            TaskPid = loom_project_coordinator:get_task_pid(State#state.coordinator, TaskId),
            Commands = maps:get(validation_commands, Options, []),
            ValidationOptions = maps:get(validation_options, Options, #{}),
            Scheduler = self(),
            Fun = fun() ->
                Result = loom_validation:run(loom_task:get_task(TaskPid), Commands, ValidationOptions),
                Scheduler ! {validation_completed, self(), Result}
            end,
            %% A supervised job dies with the project tree on a coordinator-crash
            %% restart instead of outliving it as an orphaned spawn_monitor.
            {ok, ValidatorPid} = start_job(job_sup(State), Fun),
            Monitor = erlang:monitor(process, ValidatorPid),
            Entry = #{task_id => TaskId, task_pid => TaskPid, monitor => Monitor},
            State#state{validations = maps:put(ValidatorPid, Entry, Validations)}
    end.

finish_validation(ValidatorPid, Result, State = #state{validations = Validations}) ->
    case maps:take(ValidatorPid, Validations) of
        error -> State;
        {#{task_pid := TaskPid, monitor := Monitor}, Validations1} ->
            _ = erlang:demonitor(Monitor, [flush]),
            case Result of
                {ok, Details} -> ok = loom_task:validation_result(TaskPid, succeeded, Details);
                {error, Details} -> ok = loom_task:validation_result(TaskPid, failed, Details)
            end,
            State#state{validations = Validations1}
    end.

validator_down(Monitor, ValidatorPid, normal, State) ->
    case maps:get(ValidatorPid, State#state.validations, undefined) of
        #{monitor := Monitor} -> State;
        _ -> State
    end;
validator_down(Monitor, ValidatorPid, Reason, State = #state{validations = Validations}) ->
    case maps:take(ValidatorPid, Validations) of
        {#{task_pid := TaskPid, monitor := Monitor}, Validations1} ->
            Details = #{status => failed, source => local, reason => {validator_crashed, Reason}, commands => []},
            ok = loom_task:validation_result(TaskPid, failed, Details),
            State#state{validations = Validations1};
        _ -> State
    end.

release_capacity(Ref, State) ->
    Capacity = maps:get(capacity_manager, State#state.options, loom_capacity_manager),
    _ = loom_services:capacity_call(Capacity, release, [Ref]),
    ok.

%% A worker's death does not prove its OS process tree is gone: an untrappable
%% kill (VM crash, or a supervisor shutdown escalating past its timeout) leaves
%% loom_process_guard's cleanup() still running independently. Keep the slot
%% "active" in the capacity manager -- so it cannot be reassigned -- until the
%% guard's own OS pid is confirmed gone, or a bounded timeout elapses.
schedule_capacity_release(Ref, undefined, _ExecutionId, _TaskId, State) ->
    release_capacity(Ref, State),
    State;
schedule_capacity_release(Ref, GuardPid, ExecutionId, TaskId, State) ->
    case (process_alive_check(State))(GuardPid) of
        false ->
            release_capacity(Ref, State),
            State;
        true ->
            Deadline = erlang:monotonic_time(millisecond) + reconcile_timeout_ms(State),
            Entry = #{guard_pid => GuardPid, deadline => Deadline,
                      execution_id => ExecutionId, task_id => TaskId},
            arm_reconcile_timer(Ref, State),
            State#state{reconciling = maps:put(Ref, Entry, State#state.reconciling)}
    end.

reconcile_check(Ref, State = #state{reconciling = Reconciling}) ->
    case maps:take(Ref, Reconciling) of
        error ->
            %% Already resolved by an earlier check, or never scheduled; a stale
            %% timer firing here must not release capacity a second time.
            State;
        {#{guard_pid := GuardPid, deadline := Deadline} = Entry, Reconciling1} ->
            State1 = State#state{reconciling = Reconciling1},
            case (process_alive_check(State1))(GuardPid) of
                false ->
                    release_capacity(Ref, State1),
                    State1;
                true ->
                    case erlang:monotonic_time(millisecond) >= Deadline of
                        true ->
                            log_reconcile_timeout(State1, Entry),
                            release_capacity(Ref, State1),
                            State1;
                        false ->
                            arm_reconcile_timer(Ref, State1),
                            State1#state{reconciling = maps:put(Ref, Entry, Reconciling1)}
                    end
            end
    end.

arm_reconcile_timer(Ref, State) ->
    erlang:send_after(reconcile_poll_ms(State), self(), {reconcile_check, Ref}).

process_alive_check(State) ->
    maps:get(process_alive_check, State#state.options, fun loom_runtime_local:os_process_alive/1).

reconcile_poll_ms(State) -> maps:get(capacity_reconcile_poll_ms, State#state.options, 25).
reconcile_timeout_ms(State) -> maps:get(capacity_reconcile_timeout_ms, State#state.options, 5000).

log_reconcile_timeout(State, #{guard_pid := GuardPid, task_id := TaskId, execution_id := ExecutionId}) ->
    log_operator_event(State, TaskId, capacity_reconcile_timeout,
        #{execution_id => ExecutionId, guard_pid => GuardPid}).

worker_sup(State) ->
    case maps:get(worker_sup, State#state.options, undefined) of
        undefined -> find_sibling(State#state.project_sup, loom_worker_sup);
        WorkerSup -> WorkerSup
    end.

job_sup(State) ->
    case maps:get(job_sup, State#state.options, undefined) of
        undefined -> find_sibling(State#state.project_sup, loom_job_sup);
        JobSup -> JobSup
    end.

start_job(Supervisor, Fun) when is_pid(Supervisor) ->
    loom_job_sup:start_job(Supervisor, Fun);
start_job(Module, Fun) ->
    Module:start_job(Fun).

start_worker(Supervisor, Adapter, Package, Options) when is_pid(Supervisor) ->
    loom_worker_sup:start_worker(Supervisor, Adapter, Package, Options);
start_worker(Module, Adapter, Package, Options) ->
    Module:start_worker(Adapter, Package, Options).

stop_worker(Supervisor, WorkerPid) when is_pid(Supervisor) ->
    loom_worker_sup:stop_worker(Supervisor, WorkerPid);
stop_worker(Module, WorkerPid) ->
    Module:stop_worker(WorkerPid).

task_package(Task) ->
    #{
        task_id => Task#task.id,
        title => Task#task.title,
        description => Task#task.description,
        repair_instructions => Task#task.repair_instructions,
        acceptance_criteria => Task#task.acceptance_criteria,
        expected_files => Task#task.expected_files,
        base_commit => Task#task.base_commit,
        branch => Task#task.branch,
        worktree => Task#task.worktree
    }.

new_execution(Task, State) ->
    Now = erlang:system_time(millisecond),
    WorkerOptions = maps:get(worker_options, State#state.options, #{}),
    #execution{
        id = loom_store:next_id(loom_services:store(State#state.options), "execution"),
        project_id = Task#task.project_id,
        task_id = Task#task.id,
        attempt = maps:get(attempts, Task#task.retry_policy, 0) + 1,
        status = queued,
        adapter = case maps:get(profile, State#state.options, coding) of
            embedded -> loom_operation;
            coding -> maps:get(worker_adapter, State#state.options, loom_adapter_opencode)
        end,
        model = maps:get(model, WorkerOptions, undefined),
        runtime = runtime_backend(WorkerOptions),
        queued_at = Now,
        heartbeat_at = Now,
        branch = Task#task.branch,
        worktree = Task#task.worktree,
        base_commit = Task#task.base_commit,
        log_ref = undefined
    }.

ensure_execution(undefined, Task, State) ->
    Execution = new_execution(Task, State),
    ok = loom_store:put(loom_services:store(State#state.options), executions, Execution#execution{log_ref = Execution#execution.id}),
    Execution#execution.id;
ensure_execution(ExecutionId, _Task, _State) ->
    ExecutionId.

execution_worker_options(Options, ExecutionId) ->
    RuntimeOptions0 = maps:get(runtime_options, Options, #{}),
    ExistingLogFun = maps:get(log_fun, RuntimeOptions0, undefined),
    LogFun = fun(Data) ->
        append_execution_log(Options, ExecutionId, Data),
        emit_existing_log(ExistingLogFun, Data)
    end,
    Scheduler = self(),
    %% Sent from inside the worker process, before it can ever be killed; Erlang's
    %% signal ordering guarantees this arrives at the scheduler before any later
    %% 'DOWN' for the same worker pid, so worker_down/cancel_task can rely on it.
    GuardPidFun = fun(GuardPid) -> Scheduler ! {execution_guard_pid, ExecutionId, GuardPid} end,
    Options#{
        completion_owner => Scheduler,
        execution_id => ExecutionId,
        runtime_options => RuntimeOptions0#{
            execution_id => ExecutionId, log_fun => LogFun, guard_pid_fun => GuardPidFun}
    }.

emit_existing_log(undefined, _Data) -> ok;
emit_existing_log(LogFun, Data) when is_function(LogFun, 1) ->
    _ = try LogFun(Data) catch _:_ -> ok end,
    ok.

mark_execution_running(ExecutionId, Task, WorkerPid, Adapter, Options) ->
    case loom_store:get(loom_services:store(Options), executions, ExecutionId) of
        {ok, Execution} ->
            Now = erlang:system_time(millisecond),
            Location = #{node => node(), worker_pid => WorkerPid},
            ok = loom_store:put(loom_services:store(Options), executions, Execution#execution{
                status = running,
                adapter = Adapter,
                model = maps:get(model, Options, Execution#execution.model),
                location = Location,
                started_at = Now,
                heartbeat_at = Now,
                branch = Task#task.branch,
                worktree = Task#task.worktree,
                base_commit = Task#task.base_commit,
                log_ref = ExecutionId
            });
        {error, not_found} -> ok
    end.

append_execution_log(Services, ExecutionId, Data) ->
    case loom_store:get(loom_services:store(Services), executions, ExecutionId) of
        {ok, Execution} ->
            Existing = to_binary(Execution#execution.output),
            Output = tail_binary(<<Existing/binary, (to_binary(Data))/binary>>, 262144),
            _ = loom_store:put(loom_services:store(Services), executions, Execution#execution{
                output = Output,
                heartbeat_at = erlang:system_time(millisecond)
            }),
            ok;
        {error, not_found} -> ok
    end.

finish_execution(Services, ExecutionId, Status, Result0) ->
    Result = normalize_result(Result0),
    case loom_store:get(loom_services:store(Services), executions, ExecutionId) of
        {ok, Execution} ->
            FinishedAt = maps:get(finished_at, Result, erlang:system_time(millisecond)),
            StartedAt = Execution#execution.started_at,
            Duration = maps:get(duration_ms, Result, duration_ms(StartedAt, FinishedAt)),
            Output0 = maps:get(output, Result, Execution#execution.output),
            Location = maps:merge(Execution#execution.location, result_location(Result)),
            Cancellation = case Status of
                cancelled -> maps:get(cancellation, Result, Result);
                _ -> Execution#execution.cancellation
            end,
            ok = loom_store:put(loom_services:store(Services), executions, Execution#execution{
                status = Status,
                location = Location,
                started_at = maps:get(started_at, Result, Execution#execution.started_at),
                heartbeat_at = FinishedAt,
                finished_at = FinishedAt,
                duration_ms = Duration,
                exit_status = maps:get(exit_status, Result, undefined),
                timed_out = maps:get(timed_out, Result, false),
                cancellation = Cancellation,
                commit_sha = maps:get(commit_sha, Result, undefined),
                changed_files = maps:get(changed_files, Result, []),
                output = tail_binary(to_binary(Output0), 262144),
                token_usage = maps:get(token_usage, Result, #{}),
                cost = maps:get(cost, Result, undefined),
                result = Result
            });
        {error, not_found} -> ok
    end.

cancel_task(TaskId, Actor, Reason, State = #state{workers = Workers, pending = Pending}) ->
    case find_worker(TaskId, Workers) of
        {ok, WorkerPid, #{ref := Ref, task_pid := TaskPid, execution_id := ExecutionId,
                          monitor := Monitor, guard_pid := GuardPid}} ->
            _ = erlang:demonitor(Monitor, [flush]),
            %% terminate_child waits for shutdown, escalating to a brutal kill past
            %% the timeout; either way OS cleanup may still be running afterward.
            _ = stop_worker(worker_sup(State), WorkerPid),
            ok = loom_task:cancel(TaskPid),
            Cancellation = #{actor => Actor, reason => Reason},
            finish_execution(State#state.options, ExecutionId, cancelled, #{cancellation => Cancellation}),
            log_operator_event(State, TaskId, execution_cancelled, Cancellation#{execution_id => ExecutionId}),
            State1 = State#state{workers = maps:remove(WorkerPid, Workers)},
            {ok, schedule_capacity_release(Ref, GuardPid, ExecutionId, TaskId, State1)};
        error ->
            case maps:take(TaskId, Pending) of
                {Entry = #{task_pid := TaskPid}, Pending1} ->
                    maybe_cancel_capacity(Entry, State),
                    ok = loom_task:cancel(TaskPid),
                    ExecutionId = maps:get(execution_id, Entry, undefined),
                    Cancellation = #{actor => Actor, reason => Reason},
                    finish_execution(State#state.options, ExecutionId, cancelled, #{cancellation => Cancellation}),
                    log_operator_event(State, TaskId, execution_cancelled, Cancellation#{execution_id => ExecutionId}),
                    {ok, State#state{pending = Pending1}};
                error -> cancel_unscheduled_ready(TaskId, Actor, Reason, State)
            end
    end.

cancel_unscheduled_ready(TaskId, Actor, Reason, State) ->
    try loom_project_coordinator:get_task_pid(State#state.coordinator, TaskId) of
        TaskPid ->
            case (loom_task:get_task(TaskPid))#task.status of
                Status when Status =:= ready; Status =:= waiting_for_context; Status =:= waiting_for_repair;
                            Status =:= waiting_dependencies; Status =:= waiting_gate ->
                    ok = loom_task:cancel(TaskPid),
                    log_operator_event(State, TaskId, task_cancelled_by_operator, #{actor => Actor, reason => Reason}),
                    {ok, State};
                _ -> {{error, task_not_cancellable}, State}
            end
    catch _:_ -> {{error, task_not_cancellable}, State}
    end.

find_worker(TaskId, Workers) ->
    case [{Pid, Entry} || {Pid, Entry = #{task_id := Id}} <- maps:to_list(Workers), Id =:= TaskId] of
        [{Pid, Entry} | _] -> {ok, Pid, Entry};
        [] -> error
    end.

maybe_cancel_capacity(#{ref := Ref}, State) ->
    Capacity = maps:get(capacity_manager, State#state.options, loom_capacity_manager),
    case loom_services:capacity_call(Capacity, cancel, [Ref]) of
        ok -> ok;
        {error, not_found} -> _ = loom_services:capacity_call(Capacity, release, [Ref])
    end,
    ok;
maybe_cancel_capacity(_Entry, _State) -> ok.

log_operator_event(State, TaskId, Type, Payload) ->
    _ = loom_store:append_event(loom_services:store(State#state.options), #event{
        id = loom_store:next_event_id(loom_services:store(State#state.options)),
        project_id = (State#state.project)#project.id,
        task_id = TaskId,
        type = Type,
        payload = Payload,
        at = erlang:system_time(second)
    }),
    ok.

maybe_report_cost(Result, State) when is_map(Result) ->
    case maps:get(cost, Result, undefined) of
        Cost when is_number(Cost), Cost >= 0 ->
            Capacity = maps:get(capacity_manager, State#state.options, loom_capacity_manager),
            _ = loom_services:capacity_call(Capacity, report_cost, [(State#state.project)#project.id, Cost]),
            ok;
        _ -> ok
    end;
maybe_report_cost(_Result, _State) -> ok.

normalize_result(Result) when is_map(Result) -> Result;
normalize_result(Result) -> #{reason => Result}.

result_location(Result) ->
    lists:foldl(fun
        ({_Key, undefined}, Acc) -> Acc;
        ({Key, Value}, Acc) -> Acc#{Key => Value}
    end, #{}, [
        {node, maps:get(node, Result, undefined)},
        {os_pid, maps:get(os_pid, Result, undefined)}
    ]).

duration_ms(undefined, _FinishedAt) -> undefined;
duration_ms(StartedAt, FinishedAt) -> max(0, FinishedAt - StartedAt).

tail_binary(Binary, MaxBytes) when byte_size(Binary) =< MaxBytes -> Binary;
tail_binary(Binary, MaxBytes) ->
    Start = byte_size(Binary) - MaxBytes,
    binary:part(Binary, Start, MaxBytes).

to_binary(undefined) -> <<>>;
to_binary(Value) when is_binary(Value) -> Value;
to_binary(Value) when is_list(Value) -> unicode:characters_to_binary(Value);
to_binary(Value) -> iolist_to_binary(io_lib:format("~tp", [Value])).

runtime_backend(WorkerOptions) ->
    case maps:get(runtime, WorkerOptions, loom_runtime) of
        loom_runtime -> application:get_env(loom_runtime, backend, loom_runtime_local);
        Runtime -> Runtime
    end.

find_sibling(SupPid, ChildId) ->
    {value, {_, Pid, _, _}} = lists:search(
        fun({Id, _, _, _}) -> Id =:= ChildId end,
        supervisor:which_children(SupPid)
    ),
    Pid.

workflow_active(State) ->
    case loom_store:get(loom_services:store(State#state.options), projects, (State#state.project)#project.id) of
        {ok, #project{status = active}} -> true;
        _ -> false
    end.
execution_package(Task, ExecutionId, State = #state{options = #{profile := embedded} = Options}) ->
    Project = State#state.project, W = loom_workflow:metadata(Project), S = loom_workflow:step(Project, Task#task.id),
    Store = loom_services:store(Options), Ids = maps:get(task_ids, W),
    Inputs = #{<<"workflow">> => maps:get(input, maps:get(submission, W)), <<"step">> => maps:get(input, S),
        <<"dependencies">> => maps:from_list([{D, loom_workflow:output(T)} || D <- maps:get(dependencies, S),
            {ok, T} <- [loom_store:get(Store, tasks, maps:get(D, Ids))]])},
    %% Validation of the complete bound envelope happens in the worker before
    %% any registered operation is invoked.
    case loom_protocol:digest(payload, #{schema_version => 1, value => Inputs}) of
        {ok, Digest} ->
            Envelope = (loom_workflow:envelope(Project, Task, ExecutionId))#{input => Inputs, input_digest => Digest},
            {Envelope, loom_operation, (maps:with([store, context_server], Options))#{workflow_options => Options}};
        _ -> {error, input_limit_exceeded}
    end;
execution_package(Task, _, State) ->
    {task_package(Task), maps:get(worker_adapter, State#state.options, loom_adapter_opencode),
        maps:merge(maps:get(worker_options, State#state.options, #{}), maps:with([store, context_server], State#state.options))}.

execution_outcome(#{operation_result := #{outcome := Outcome}}) ->
    case Outcome of completed -> completed; failed -> failed; cancelled -> cancelled; _ -> uncertain end;
execution_outcome(_) -> completed.

capacity_denied(TaskId, #{task_pid := TaskPid}, _Reason, State = #state{options = #{profile := embedded}}) ->
    ok = gen_statem:call(TaskPid, operation_denied),
    State#state{pending = maps:remove(TaskId, State#state.pending)};
capacity_denied(TaskId, Entry, Reason, State) ->
    State#state{pending = maps:put(TaskId, Entry#{denied => Reason}, State#state.pending)}.
