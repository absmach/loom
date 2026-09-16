%% One repair job per project. Planning uses the same capacity/budget admission
%% as workers, with a deadline covering both queueing and generation.
-module(loom_repair_coordinator).
-behaviour(gen_server).
-include("loom_code_store.hrl").
-export([start_link/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

start_link(Sup, Project, Options) -> gen_server:start_link(?MODULE, {Sup, Project, Options}, []).
init({Sup, Project, Options}) ->
    process_flag(trap_exit, true),
    self() ! bootstrap,
    {ok, #{supervisor => Sup, project => Project, options => Options,
           config => maps:get(repair_planner, Options, false), busy => undefined, rounds => 0}}.
handle_call(_, _, State) -> {reply, {error, unknown_call}, State}.
handle_cast(_, State) -> {noreply, State}.
handle_info(bootstrap, State) ->
    {loom_code_project_coordinator, C, _, _} = lists:keyfind(loom_code_project_coordinator, 1,
        supervisor:which_children(maps:get(supervisor, State))),
    ok = loom_code_project_coordinator:subscribe(C, self()),
    self() ! next,
    {noreply, State#{coordinator => C}};
handle_info(next, State = #{busy := undefined}) -> {noreply, start_next(State)};
handle_info({task_status, Id, _}, State = #{busy := #{task_id := Id, version := Version}}) ->
    Next = case waiting(maps:get(options, State), Id, Version) of true -> State; false -> finish({error, task_changed}, State) end,
    self() ! next,
    {noreply, Next};
handle_info({task_status, _, _}, State) -> self() ! next, {noreply, State};
handle_info({capacity_granted, Ref, _}, State = #{busy := #{capacity_ref := Ref}}) ->
    {noreply, launch(State)};
handle_info({capacity_granted, Ref, _}, State) ->
    Capacity = capacity(State), _ = loom_code_services:capacity_call(Capacity, release, [Ref]), {noreply, State};
handle_info({capacity_denied, Ref, _, Reason}, State = #{busy := #{capacity_ref := Ref}}) ->
    {noreply, finish({error, Reason}, State)};
handle_info({repair_result, Pid, Result}, State = #{busy := #{pid := Pid}}) ->
    report_cost(Result, State),
    {noreply, finish(Result, State)};
handle_info({repair_deadline, Id, Version}, State = #{busy := #{task_id := Id, version := Version}}) ->
    {noreply, finish({error, repair_timeout}, State)};
handle_info({'DOWN', Ref, process, Pid, _}, State = #{busy := #{pid := Pid, monitor := Ref}}) ->
    {noreply, finish({error, repair_planner_stopped}, State)};
handle_info(_, State) -> {noreply, State}.
terminate(_, State) -> stop_job(State).

start_next(State = #{config := false}) -> State;
start_next(State = #{project := Project}) ->
    case active_project(maps:get(options, State), Project#project.id) of
        true -> start_waiting(State);
        false -> State
    end.
start_waiting(State = #{project := Project, config := Config, rounds := Rounds}) ->
    Tasks = lists:sort(loom_code_store:list_by(loom_code_services:store(maps:get(options, State)), tasks, fun(T) ->
        T#task.project_id =:= Project#project.id andalso T#task.status =:= waiting_for_repair
    end)),
    case Tasks of
        [] -> State;
        [Task | _] ->
            Id = Task#task.id, Version = length(Task#task.repair_history),
            Pid = loom_code_project_coordinator:get_task_pid(maps:get(coordinator, State), Id),
            case Rounds >= maps:get(max_replans, Config, 3) of
                true ->
                    _ = loom_code_task:escalate_repair(Pid, Version, repair_round_limit),
                    self() ! next, State;
                false -> reserve(Task, Version, State#{rounds => Rounds + 1})
            end
    end.

reserve(Task, Version, State) ->
    Config = maps:get(config, State), Timeout = maps:get(timeout_ms, Config, 60000),
    Capacity = capacity(State),
    Result = try loom_code_services:capacity_call(Capacity, request, [Task#task.project_id, Task#task.id, Task#task.requested_by,
                                  Task#task.priority, self()])
             catch _:_ -> {denied, capacity_unavailable} end,
    Job = #{task_id => Task#task.id, version => Version},
    case Result of
        {denied, Reason} -> finish({error, Reason}, State#{busy => Job});
        {Admission, Ref} ->
            Timer = erlang:send_after(Timeout, self(), {repair_deadline, Task#task.id, Version}),
            Next = State#{busy => Job#{capacity_ref => Ref, timer => Timer}},
            case Admission of granted -> launch(Next); queued -> Next end
    end.

launch(State = #{busy := #{task_id := Id, version := Version} = Job}) ->
    case waiting(maps:get(options, State), Id, Version) of
        false -> finish({error, task_changed}, State);
        true ->
            {ok, Task} = loom_code_store:get(loom_code_services:store(maps:get(options, State)), tasks, Id),
            Parent = self(),
            {Pid, Ref} = spawn_opt(fun() ->
                Result = replan(Task, maps:get(project, State), maps:get(config, State), maps:get(options, State)),
                Parent ! {repair_result, self(), Result}
            end, [link, monitor]),
            log(maps:get(options, State), Task, repair_planning_started, #{round => maps:get(rounds, State)}),
            State#{busy => Job#{pid => Pid, monitor => Ref}}
    end.

waiting(Services, Id, Version) ->
    case loom_code_store:get(loom_code_services:store(Services), tasks, Id) of
        {ok, T = #task{status = waiting_for_repair}} ->
            active_project(Services, T#task.project_id) andalso length(T#task.repair_history) =:= Version;
        _ -> false
    end.
active_project(Services, Id) ->
    case loom_code_store:get(loom_code_services:store(Services), projects, Id) of {ok, #project{status = active}} -> true; _ -> false end.

finish(Result, State = #{busy := #{task_id := Id, version := Version}, coordinator := C}) ->
    stop_job(State),
    case waiting(maps:get(options, State), Id, Version) of
        false -> ok;
        true ->
            Pid = loom_code_project_coordinator:get_task_pid(C, Id),
            case loom_repair:normalize(Result) of
                {operator, Reason} -> escalate(maps:get(options, State), Pid, Version, Reason);
                {repair, Plan} ->
                    case loom_code_project_coordinator:apply_repair(C, Id, Version, Plan) of
                        ok -> ok;
                        {error, Reason} -> escalate(maps:get(options, State), Pid, Version, Reason)
                    end
            end
    end,
    self() ! next,
    State#{busy => undefined}.

escalate(Services, Pid, Version, Reason) ->
    case loom_code_task:escalate_repair(Pid, Version, Reason) of
        ok -> log(Services, loom_code_task:get_task(Pid), repair_escalated, #{reason => Reason});
        _ -> ok
    end.

stop_job(#{busy := undefined}) -> ok;
stop_job(State = #{busy := Job}) ->
    case Job of
        #{pid := Pid, monitor := Ref} -> erlang:demonitor(Ref, [flush]), unlink(Pid), exit(Pid, kill);
        _ -> ok
    end,
    case maps:find(timer, Job) of {ok, Timer} -> erlang:cancel_timer(Timer); _ -> ok end,
    case maps:find(capacity_ref, Job) of
        {ok, CapacityRef} ->
            Capacity = capacity(State),
            %% Best effort, already silently ignored on failure -- so a slow
            %% or unresponsive capacity manager (confirmed via direct
            %% reproduction: a suspended capacity manager makes this take
            %% exactly the default gen_server:call timeout, ~5s) must not be
            %% allowed to stall this call's caller. stop_job/1 runs both from
            %% terminate/2 (stalling the whole supervision tree's shutdown)
            %% and from finish/2 on every ordinary repair completion. Safe to
            %% bound tightly; see loom_code_capacity_manager:release/2.
            try _ = loom_code_services:capacity_call(Capacity, cancel, [CapacityRef, 1000]), _ = loom_code_services:capacity_call(Capacity, release, [CapacityRef, 1000])
            catch _:_ -> ok end;
        _ -> ok
    end,
    ok.

capacity(State) -> maps:get(capacity_manager, maps:get(options, State), loom_code_capacity_manager).
report_cost({ok, #{runtime := Runtime}}, State) when is_map(Runtime) ->
    case maps:get(cost, Runtime, undefined) of
        Cost when is_number(Cost), Cost >= 0 ->
            Capacity = capacity(State),
            _ = loom_code_services:capacity_call(Capacity, report_cost, [(maps:get(project, State))#project.id, Cost]), ok;
        _ -> ok
    end;
report_cost(_, _) -> ok.

replan(Task, Project, Config, Options) ->
    try
        %% A failed worker may already have committed changes. Inspect its HEAD,
        %% while retaining the original baseline and output in the evidence.
        RepoOptions = case Task#task.worktree of
            undefined -> Options#{base_ref => maps:get(base_ref, Options, "HEAD")};
            Worktree -> Options#{repo_path => Worktree, base_ref => "HEAD"}
        end,
        {ok, Snapshot} = loom_repository_context:open(RepoOptions),
        Context = loom_code_services:context_call(Options, shared, [Project#project.id, Snapshot, 20]),
        Tasks = loom_code_store:list_by(loom_code_services:store(Options), tasks, fun(T) -> T#task.project_id =:= Project#project.id end),
        Package = loom_repair:bounded(#{
            objective => loom_objective:to_map(Project#project.objective_document),
            task => loom_repair:task_map(Task),
            original_baseline => Task#task.base_commit,
            execution_history => [execution_feedback(E) || E <- tail(Task#task.execution_history)],
            validation_history => tail(Task#task.validation_history),
            review_history => tail(Task#task.review_history),
            repair_history => tail(Task#task.repair_history),
            history_counts => #{execution => length(Task#task.execution_history),
                validation => length(Task#task.validation_history), review => length(Task#task.review_history),
                repair => length(Task#task.repair_history), retained_per_history => 3},
            shared_context => Context, graph => [loom_repair:task_map(T) || T <- Tasks],
            repository_context => loom_repository_context:overview(Snapshot)}),
        true = byte_size(iolist_to_binary(json:encode(Package))) =< 262144,
        Adapter = maps:get(adapter, Config, loom_planner_adapter_claude),
        AO = maps:merge(maps:get(adapter_options, Config, #{}), maps:with([context_server], Options)), Timeout = maps:get(timeout_ms, Config, 60000),
        Runtime = maps:get(runtime_options, AO, #{}),
        Bounded = AO#{repository_snapshot => Snapshot,
            timeout_ms => min(Timeout, maps:get(timeout_ms, AO, Timeout)),
            runtime_options => Runtime#{timeout_ms => min(Timeout, maps:get(timeout_ms, Runtime, Timeout))}},
        Result = Adapter:replan(Package, Bounded),
        case loom_repository_context:current(Snapshot) of
            ok -> attach_evidence(Result, Snapshot);
            Error -> Error
        end
    catch _:_ -> {error, repair_planning_failed} end.

execution_feedback({failed, Reason}) -> #{status => failed, result => Reason};
execution_feedback(Result) -> Result.

tail(L) -> lists:reverse(lists:sublist(lists:reverse(L), 3)).
attach_evidence({ok, Result}, Snapshot) when is_map(Result) ->
    Evidence = maps:get(planning_context, Result, #{}),
    {ok, Result#{planning_context => Evidence#{baseline_revision => maps:get(baseline_revision, Snapshot)}}};
attach_evidence(Result, _) -> Result.
log(Services, Task, Type, Payload) ->
    loom_code_store:append_event(loom_code_services:store(Services), #event{id = loom_code_store:next_event_id(loom_code_services:store(Services)), project_id = Task#task.project_id,
        task_id = Task#task.id, type = Type, payload = Payload, at = erlang:system_time(second)}).
