-module(loom_scheduler).

-behaviour(gen_server).

-include_lib("loom_store/include/loom_store.hrl").

-export([start_link/3, status/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-record(state, {
    project_sup,
    project,
    coordinator,
    options = #{},
    pending = #{},
    workers = #{},
    validations = #{}
}).

start_link(ProjectSup, Project, Options) ->
    gen_server:start_link(?MODULE, {ProjectSup, Project, Options}, []).

status(Pid) ->
    gen_server:call(Pid, status).

init({ProjectSup, Project, Options}) ->
    self() ! bootstrap,
    {ok, #state{project_sup = ProjectSup, project = Project, options = Options}}.

handle_call(status, _From, State) ->
    {reply, #{pending => State#state.pending, workers => State#state.workers, validations => State#state.validations}, State};
handle_call(_Message, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info(bootstrap, State = #state{project_sup = ProjectSup, options = Options}) ->
    Coordinator = find_sibling(ProjectSup, loom_project_coordinator),
    State1 = State#state{coordinator = Coordinator},
    case maps:get(scheduler_enabled, Options, false) of
        true ->
            ok = loom_project_coordinator:subscribe(Coordinator, self()),
            #{task_status := Statuses} = loom_project_coordinator:get_status(Coordinator),
            maps:foreach(fun(TaskId, ready) -> self() ! {task_status, TaskId, ready}; (_, _) -> ok end, Statuses),
            {noreply, State1};
        false ->
            {noreply, State1}
    end;
handle_info({task_status, TaskId, ready}, State) ->
    {noreply, maybe_request_capacity(TaskId, State)};
handle_info({task_status, TaskId, validating}, State) ->
    {noreply, maybe_start_validation(TaskId, State)};
handle_info({capacity_granted, Ref, TaskId}, State) ->
    {noreply, dispatch(TaskId, Ref, State)};
handle_info({worker_completed, WorkerPid, Result}, State) ->
    {noreply, finish_worker(WorkerPid, Result, State)};
handle_info({validation_completed, ValidatorPid, Result}, State) ->
    {noreply, finish_validation(ValidatorPid, Result, State)};
handle_info({'DOWN', Monitor, process, ValidatorPid, Reason}, State) ->
    {noreply, validator_down(Monitor, ValidatorPid, Reason, State)};
handle_info(_Message, State) ->
    {noreply, State}.

maybe_request_capacity(TaskId, State = #state{pending = Pending}) ->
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
            Capacity = maps:get(capacity_manager, State#state.options, loom_capacity_manager),
            Result = Capacity:request(
                Task#task.project_id,
                TaskId,
                (State#state.project)#project.requested_by,
                Task#task.priority,
                self()
            ),
            case Result of
                {granted, Ref} -> dispatch(TaskId, Ref, State);
                {queued, Ref} -> State#state{pending = maps:put(TaskId, #{ref => Ref, task_pid => TaskPid}, Pending)};
                {denied, Reason} -> State#state{pending = maps:put(TaskId, #{denied => Reason, task_pid => TaskPid}, Pending)}
            end
    end.

dispatch(TaskId, Ref, State) ->
    TaskPid = loom_project_coordinator:get_task_pid(State#state.coordinator, TaskId),
    Task = loom_task:get_task(TaskPid),
    case prepare_task(Task, State) of
        {ok, PreparedTask} ->
            ok = loom_task:set_workspace(TaskPid, PreparedTask),
            ok = loom_task:start_running(TaskPid),
            Package = task_package(PreparedTask),
            Adapter = maps:get(worker_adapter, State#state.options, loom_adapter_opencode),
            WorkerOptions0 = maps:get(worker_options, State#state.options, #{}),
            WorkerOptions = WorkerOptions0#{completion_owner => self()},
            WorkerSup = worker_sup(State),
            case start_worker(WorkerSup, Adapter, Package, WorkerOptions) of
                {ok, WorkerPid} ->
                    Entry = #{ref => Ref, task_id => TaskId, task_pid => TaskPid},
                    Pending1 = maps:remove(TaskId, State#state.pending),
                    State#state{pending = Pending1, workers = maps:put(WorkerPid, Entry, State#state.workers)};
                {error, Reason} ->
                    fail_dispatch(TaskPid, Ref, {worker_start_failed, Reason}, State)
            end;
        {error, Reason} ->
            ok = loom_task:start_running(TaskPid),
            fail_dispatch(TaskPid, Ref, {workspace_failed, Reason}, State)
    end.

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
        {#{ref := Ref, task_pid := TaskPid}, Workers1} ->
            case Result of
                {ok, ExecutionResult} -> ok = loom_task:complete_running(TaskPid, ExecutionResult);
                {error, Reason} -> ok = loom_task:fail_running(TaskPid, Reason)
            end,
            release_capacity(Ref, State),
            WorkerSup = worker_sup(State),
            _ = stop_worker(WorkerSup, WorkerPid),
            State#state{workers = Workers1}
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
            {ValidatorPid, Monitor} = spawn_monitor(fun() ->
                Result = loom_validation:run(loom_task:get_task(TaskPid), Commands, ValidationOptions),
                Scheduler ! {validation_completed, self(), Result}
            end),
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
    _ = Capacity:release(Ref),
    ok.

worker_sup(State) ->
    case maps:get(worker_sup, State#state.options, undefined) of
        undefined -> find_sibling(State#state.project_sup, loom_worker_sup);
        WorkerSup -> WorkerSup
    end.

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
        acceptance_criteria => Task#task.acceptance_criteria,
        expected_files => Task#task.expected_files,
        base_commit => Task#task.base_commit,
        branch => Task#task.branch,
        worktree => Task#task.worktree
    }.

find_sibling(SupPid, ChildId) ->
    {value, {_, Pid, _, _}} = lists:search(
        fun({Id, _, _, _}) -> Id =:= ChildId end,
        supervisor:which_children(SupPid)
    ),
    Pid.
