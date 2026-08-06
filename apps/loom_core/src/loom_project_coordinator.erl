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
    mark_task_integrated/2
]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-record(state, {
    project :: #project{},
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

mark_task_integrated(Pid, TaskId) ->
    gen_server:call(Pid, {task_integrated, TaskId}).

init({ProjectSupPid, Project, Tasks, Options}) ->
    ok = loom_store:put(projects, Project),
    log_event(Project#project.id, undefined, project_created, #{}),
    %% Deferred: looking up the sibling TaskSupervisor via
    %% supervisor:which_children/1 must NOT happen synchronously in init/1.
    %% This child is being started BY ProjectSupPid's own init_children
    %% sequence, which is itself blocked waiting for our start_link to ack —
    %% calling back into it here would deadlock. Ack first (return from
    %% init/1), then bootstrap once we're in the normal message loop.
    self() ! {bootstrap, ProjectSupPid, Tasks},
    State = #state{
        project = Project,
        task_pids = #{},
        task_status = #{},
        task_deps = #{},
        auto_complete = maps:get(auto_complete, Options, true),
        dependency_gate = maps:get(dependency_gate, Options, completed)
    },
    {ok, State}.

handle_call(get_status, _From, State = #state{project = Project, task_status = Statuses, task_pids = Pids}) ->
    {reply, #{project => Project, task_status => Statuses, task_pids => Pids}, State};
handle_call({subscribe, Subscriber}, _From, State) ->
    _ = monitor(process, Subscriber),
    {reply, ok, State#state{subscribers = lists:usort([Subscriber | State#state.subscribers])}};
handle_call(complete_project, _From, State) ->
    {reply, ok, mark_project_completed(State)};
handle_call({task_integrated, TaskId}, _From, State) ->
    State1 = State#state{integrated = maps:put(TaskId, true, State#state.integrated)},
    {reply, ok, evaluate_readiness(State1)};
handle_call(_Msg, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Msg, State) -> {noreply, State}.

handle_info({bootstrap, ProjectSupPid, Tasks}, State) ->
    TaskSupPid = find_sibling(ProjectSupPid, loom_task_sup),
    TaskPids = lists:foldl(
        fun(Task, Acc) ->
            {ok, Pid} = loom_task_sup:start_task(TaskSupPid, Task, self()),
            maps:put(Task#task.id, Pid, Acc)
        end,
        #{},
        Tasks
    ),
    TaskDeps = maps:from_list([{Task#task.id, Task#task.dependencies} || Task <- Tasks]),
    self() ! evaluate_readiness,
    {noreply, State#state{task_pids = TaskPids, task_deps = TaskDeps}};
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

%% Uses the Dependencies snapshot taken at bootstrap time (task_deps), not a
%% live round-trip to each loom_task process — calling back into a task
%% synchronously from this handler is unnecessary (deps are static) and, if
%% it raced a task's own outbound message during enter-processing, was
%% observed to wedge the coordinator's single process indefinitely.
evaluate_readiness(State = #state{task_pids = Pids, task_status = Statuses, task_deps = Deps}) ->
    maps:foreach(
        fun(TaskId, Pid) ->
            case maps:get(TaskId, Statuses, undefined) of
                waiting_dependencies ->
                    TaskDeps = maps:get(TaskId, Deps, []),
                    case dependencies_satisfied(TaskDeps, State) of
                        true -> loom_task:mark_ready_async(Pid);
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
            mark_project_completed(State);
        false ->
            State
    end.

mark_project_completed(State = #state{project = #project{status = completed}}) ->
    State;
mark_project_completed(State = #state{project = Project}) ->
    Project1 = Project#project{status = completed},
    ok = loom_store:put(projects, Project1),
    log_event(Project1#project.id, undefined, project_completed, #{}),
    ok = loom_notification_service:publish(project_completed, Project1#project.id, undefined),
    State#state{project = Project1}.

log_event(ProjectId, TaskId, Type, Payload) ->
    Event = #event{
        id = loom_store:next_event_id(),
        project_id = ProjectId,
        task_id = TaskId,
        type = Type,
        payload = Payload,
        at = erlang:system_time(second)
    },
    ok = loom_store:append_event(Event).
