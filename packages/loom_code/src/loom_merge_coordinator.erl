-module(loom_merge_coordinator).

-behaviour(gen_server).

-include("loom_code_store.hrl").

-export([start_link/3, start_link/4, approve/3, retry/2, status/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-record(state, {
    project_sup,
    project,
    coordinator,
    options = #{},
    expected = [],
    dependencies = #{},
    candidates = #{},
    pending_approval = #{},
    merged = #{},
    failed = #{}
}).

start_link(ProjectSup, Project, Options) ->
    start_link(ProjectSup, Project, [], Options).

start_link(ProjectSup, Project, Tasks, Options) ->
    gen_server:start_link(?MODULE, {ProjectSup, Project, Tasks, Options}, []).

approve(Pid, TaskId, ApprovedBy) ->
    gen_server:call(Pid, {approve, TaskId, ApprovedBy}, infinity).

retry(Pid, TaskId) ->
    gen_server:call(Pid, {retry, TaskId}, infinity).

status(Pid) ->
    gen_server:call(Pid, status).

init({ProjectSup, Project, Tasks, Options}) ->
    self() ! bootstrap,
    {ok, #state{
        project_sup = ProjectSup,
        project = Project,
        options = Options,
        expected = lists:sort([Task#task.id || Task <- Tasks]),
        dependencies = maps:from_list([
            {Task#task.id, Task#task.dependencies} || Task <- Tasks
        ])
    }}.

handle_call(status, _From, State) ->
    {reply, status_map(State), State};
handle_call({approve, TaskId, ApprovedBy}, _From, State) ->
    case maps:get(TaskId, State#state.pending_approval, undefined) of
        undefined ->
            {reply, {error, not_pending_approval}, State};
        TaskPid ->
            case dependencies_merged(TaskId, State) of
                false -> {reply, {error, dependencies_not_merged}, State};
                true ->
                    {Reply, State1} = merge_candidate(TaskId, TaskPid, ApprovedBy, State),
                    {reply, Reply, State1}
            end
    end;
handle_call({retry, TaskId}, _From, State) ->
    case maps:take(TaskId, State#state.failed) of
        error ->
            {reply, {error, not_failed}, State};
        {#{task_pid := TaskPid}, Failed1} ->
            State1 = State#state{
                failed = Failed1,
                candidates = maps:put(TaskId, TaskPid, State#state.candidates)
            },
            {reply, ok, process_candidates(State1)}
    end;
handle_call(_Message, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info(bootstrap, State = #state{project_sup = ProjectSup, options = Options, project = Project}) ->
    Coordinator = find_sibling(ProjectSup, loom_code_project_coordinator),
    State1 = State#state{coordinator = Coordinator},
    case maps:get(merge_enabled, Options, false) of
        true ->
            ok = loom_code_project_coordinator:subscribe(Coordinator, self()),
            #{task_status := Statuses, task_pids := Pids, task_deps := Deps} = loom_code_project_coordinator:get_status(Coordinator),
            {Merged, Failed} = reconcile_merge_state(Options, Project#project.id, Pids),
            State2 = State1#state{dependencies = Deps, expected = lists:sort(maps:keys(Deps)),
                                   merged = Merged, failed = Failed},
            %% A resumed task's own state_enter notification can reach us via
            %% the live subscription above (registered before this snapshot is
            %% even read) independently of this resend -- so `merged`/`failed`
            %% must already be seeded in State2 before either path can run,
            %% and the actual candidacy guard lives in the {task_status, ...}
            %% clause below, not here. This resend only catches a task that
            %% was already `completed` at snapshot time; the guard there is
            %% what makes it safe regardless of which path notices it first.
            maps:foreach(fun(TaskId, completed) -> self() ! {task_status, TaskId, completed}; (_, _) -> ok end, Statuses),
            {noreply, State2};
        false ->
            {noreply, State1}
    end;
handle_info({task_graph_changed, Deps}, State) ->
    {noreply, State#state{dependencies = Deps, expected = lists:sort(maps:keys(Deps))}};
handle_info({task_status, TaskId, completed}, State) ->
    %% Already resolved before a restart (or already processed): do not
    %% re-merge an integrated task, and do not silently re-attempt one that
    %% already failed -- see reconcile_merge_state/2.
    case maps:is_key(TaskId, State#state.merged) orelse maps:is_key(TaskId, State#state.failed) of
        true ->
            {noreply, State};
        false ->
            TaskPid = loom_code_project_coordinator:get_task_pid(State#state.coordinator, TaskId),
            Candidates1 = maps:put(TaskId, TaskPid, State#state.candidates),
            {noreply, process_candidates(State#state{candidates = Candidates1})}
    end;
handle_info(_Message, State) ->
    {noreply, State}.

%% Reconstructs merge outcomes from the durable `merges` records instead of
%% leaving them at the in-memory default of `#{}` on every restart. A task
%% with any `completed` record is merged, full stop, regardless of how many
%% `failed` attempts preceded it -- a later success always wins. Only a task
%% with failed-only history, and a currently-resolvable task pid, becomes a
%% reconstructed `failed` entry (so retry/2 keeps working exactly as before
%% the restart); a completed task with no merge record at all (it finished
%% but a merge was never attempted before the crash) is left out of both
%% maps entirely, so it still becomes a fresh candidate as today.
reconcile_merge_state(Services, ProjectId, TaskPids) ->
    Merges = loom_code_store:list_by(loom_code_services:store(Services), merges, fun(M) -> M#merge.project_id =:= ProjectId end),
    ByTask = lists:foldl(fun(M, Acc) ->
        maps:update_with(M#merge.task_id, fun(Existing) -> [M | Existing] end, [M], Acc)
    end, #{}, Merges),
    maps:fold(fun(TaskId, Records, {MergedAcc, FailedAcc}) ->
        case [M || M <- Records, M#merge.status =:= completed] of
            [Completed | _] -> {maps:put(TaskId, Completed#merge.result, MergedAcc), FailedAcc};
            [] ->
                case maps:find(TaskId, TaskPids) of
                    {ok, TaskPid} ->
                        Latest = hd(lists:sort(fun(A, B) -> A#merge.at >= B#merge.at end, Records)),
                        Failure = #{task_pid => TaskPid, approved_by => Latest#merge.approved_by,
                                    reason => maps:get(reason, Latest#merge.result, undefined)},
                        {MergedAcc, maps:put(TaskId, Failure, FailedAcc)};
                    error -> {MergedAcc, FailedAcc}
                end
        end
    end, {#{}, #{}}, ByTask).

process_candidates(State = #state{project = #project{autonomy_level = supervised}}) ->
    NewPending = maps:without(maps:keys(State#state.pending_approval), State#state.candidates),
    maps:foreach(fun(TaskId, _TaskPid) -> log_event(State, TaskId, merge_approval_required, #{}) end, NewPending),
    State#state{pending_approval = maps:merge(State#state.pending_approval, NewPending)};
process_candidates(State = #state{project = #project{autonomy_level = trusted}}) ->
    case runnable_candidate(State) of
        none -> maybe_complete_project(State);
        {TaskId, TaskPid} ->
            {_Reply, State1} = merge_candidate(TaskId, TaskPid, automatic, State),
            process_candidates(State1)
    end.

runnable_candidate(State) ->
    Runnable = [
        {TaskId, TaskPid}
     || {TaskId, TaskPid} <- maps:to_list(State#state.candidates),
        dependencies_merged(TaskId, State)
    ],
    case lists:sort(Runnable) of
        [] -> none;
        [Candidate | _] -> Candidate
    end.

dependencies_merged(TaskId, State) ->
    Dependencies = maps:get(TaskId, State#state.dependencies, []),
    lists:all(fun(Dependency) -> maps:is_key(Dependency, State#state.merged) end, Dependencies).

merge_candidate(TaskId, TaskPid, ApprovedBy, State) ->
    Task = loom_code_task:get_task(TaskPid),
    Backend = maps:get(merge_backend, State#state.options, loom_merge_git),
    case Backend:merge(Task, State#state.options) of
        {ok, Result} ->
            persist_merge(State, Task, completed, ApprovedBy, Result),
            log_event(State, TaskId, merge_completed, Result),
            ok = loom_code_project_coordinator:mark_task_integrated(State#state.coordinator, TaskId),
            State1 = State#state{
                candidates = maps:remove(TaskId, State#state.candidates),
                pending_approval = maps:remove(TaskId, State#state.pending_approval),
                merged = maps:put(TaskId, Result, State#state.merged),
                failed = maps:remove(TaskId, State#state.failed)
            },
            {ok, maybe_complete_project(State1)};
        {error, Reason} ->
            Result = #{reason => Reason},
            persist_merge(State, Task, failed, ApprovedBy, Result),
            Event = case is_conflict(Reason) of true -> merge_conflict_detected; false -> merge_failed end,
            log_event(State, TaskId, Event, Result),
            Failure = #{task_pid => TaskPid, reason => Reason, approved_by => ApprovedBy},
            State1 = State#state{
                candidates = maps:remove(TaskId, State#state.candidates),
                pending_approval = maps:remove(TaskId, State#state.pending_approval),
                failed = maps:put(TaskId, Failure, State#state.failed)
            },
            {{error, Reason}, State1}
    end.

maybe_complete_project(State) ->
    %% The graph owner checks all current tasks. A delayed graph notification
    %% must never let a stale expected list complete a project prematurely.
    ok = loom_code_project_coordinator:complete_project(State#state.coordinator),
    State.

persist_merge(State, Task, Status, ApprovedBy, Result) ->
    Merge = #merge{
        id = loom_code_store:next_id(loom_code_services:store(State#state.options), "merge"),
        project_id = Task#task.project_id,
        task_id = Task#task.id,
        source_branch = Task#task.branch,
        target_branch = maps:get(target_branch, State#state.options, "main"),
        commit_sha = maps:get(commit_sha, Result, undefined),
        status = Status,
        approved_by = ApprovedBy,
        result = Result,
        at = erlang:system_time(second)
    },
    loom_code_store:put(loom_code_services:store(State#state.options), merges, Merge).

is_conflict({rebase_conflict, _, _}) -> true;
is_conflict({merge_conflict, _, _}) -> true;
is_conflict(_) -> false.

log_event(State, TaskId, Type, Payload) ->
    loom_code_store:append_event(loom_code_services:store(State#state.options), #event{
        id = loom_code_store:next_event_id(loom_code_services:store(State#state.options)),
        project_id = (State#state.project)#project.id,
        task_id = TaskId,
        type = Type,
        payload = Payload,
        at = erlang:system_time(second)
    }).

status_map(State) ->
    #{
        expected => State#state.expected,
        candidates => State#state.candidates,
        pending_approval => State#state.pending_approval,
        merged => State#state.merged,
        failed => State#state.failed
    }.

find_sibling(SupPid, ChildId) ->
    {value, {_, Pid, _, _}} = lists:search(
        fun({Id, _, _, _}) -> Id =:= ChildId end,
        supervisor:which_children(SupPid)
    ),
    Pid.
