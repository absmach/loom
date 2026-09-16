%% Objective assessment is admitted like any worker. Its deadline includes queue
%% time, and only the current evaluating round may consume a result.
-module(loom_acceptance_coordinator).
-behaviour(gen_server).
-include("loom_code_store.hrl").
-export([start_link/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

start_link(Sup, Project, Options) -> gen_server:start_link(?MODULE, {Sup, Project, Options}, []).
init({Sup, Project, Options}) ->
    process_flag(trap_exit, true),
    Config = maps:get(acceptance_planner, Options, false),
    case loom_acceptance:valid_config(Config) of
        false -> {stop, invalid_acceptance_configuration};
        true ->
            self() ! bootstrap,
            {ok, #{supervisor => Sup, project_id => Project#project.id, options => Options,
                   config => Config, busy => undefined}}
    end.

handle_call(_, _, State) -> {reply, {error, unknown_call}, State}.
handle_cast(_, State) -> {noreply, State}.
handle_info(bootstrap, State) ->
    {loom_code_project_coordinator, C, _, _} = lists:keyfind(loom_code_project_coordinator, 1,
        supervisor:which_children(maps:get(supervisor, State))),
    ok = loom_code_project_coordinator:subscribe(C, self()),
    self() ! next,
    {noreply, State#{coordinator => C}};
handle_info(next, State = #{busy := undefined}) -> {noreply, start_next(State)};
handle_info({project_status, _, _}, State) ->
    Next = invalidate(State), self() ! next, {noreply, Next};
handle_info({task_status, _, _}, State) ->
    Next = invalidate(State), self() ! next, {noreply, Next};
handle_info({capacity_granted, Ref, _}, State = #{busy := #{capacity_ref := Ref}}) ->
    {noreply, launch(State)};
handle_info({capacity_granted, Ref, _}, State) ->
    release(Ref, State), {noreply, State};
handle_info({capacity_denied, Ref, _, Reason}, State = #{busy := #{capacity_ref := Ref}}) ->
    {noreply, finish({error, Reason}, State)};
handle_info({acceptance_cost, Pid, Raw}, State = #{busy := #{pid := Pid}}) ->
    report_cost(Raw, State), {noreply, State};
handle_info({acceptance_result, Pid, Result}, State = #{busy := #{pid := Pid}}) ->
    {noreply, finish(Result, State)};
handle_info({acceptance_deadline, Round}, State = #{busy := #{round := Round}}) ->
    {noreply, finish({error, acceptance_timeout}, State)};
handle_info({'DOWN', Ref, process, Pid, _}, State = #{busy := #{pid := Pid, monitor := Ref}}) ->
    {noreply, finish({error, acceptance_planner_stopped}, State)};
handle_info(_, State) -> {noreply, State}.
terminate(_, State) -> stop_job(State).

start_next(State = #{config := false}) -> State;
start_next(State = #{project_id := Id, config := Config}) ->
    case loom_code_store:get(loom_code_services:store(maps:get(options, State)), projects, Id) of
        {ok, Project = #project{status = evaluating, acceptance = #{status := evaluating, round := Round}}} ->
            case Round =< maps:get(max_rounds, Config, 3) of
                true -> reserve(Project, Round, State);
                false -> finish({error, acceptance_round_limit}, State#{busy => #{round => Round}})
            end;
        _ -> State
    end.

reserve(Project, Round, State = #{config := Config}) ->
    Timeout = maps:get(timeout_ms, Config, 60000),
    Job = #{round => Round, deadline => now_ms() + Timeout,
            timer => erlang:send_after(Timeout, self(), {acceptance_deadline, Round})},
    Capacity = capacity(State),
    Result = try loom_code_services:capacity_call(Capacity, request, [Project#project.id, undefined, Project#project.requested_by, normal, self()])
             catch _:_ -> {denied, capacity_unavailable} end,
    Next = State#{busy => Job},
    case Result of
        {denied, Reason} -> finish({error, Reason}, Next);
        {granted, Ref} -> launch(Next#{busy => Job#{capacity_ref => Ref}});
        {queued, Ref} -> Next#{busy => Job#{capacity_ref => Ref}};
        _ -> finish({error, capacity_unavailable}, Next)
    end.

launch(State = #{busy := Job = #{round := Round, deadline := Deadline}}) ->
    case {waiting(maps:get(options, State), State, Round), Deadline - now_ms()} of
        {false, _} -> invalidate(State);
        {true, Remaining} when Remaining =< 0 -> finish({error, acceptance_timeout}, State);
        {true, Remaining} ->
            {ok, Project} = loom_code_store:get(loom_code_services:store(maps:get(options, State)), projects, maps:get(project_id, State)),
            Parent = self(),
            {Pid, Ref} = spawn_opt(fun() ->
                Result = assess(Project, Round, Remaining, maps:get(config, State), maps:get(options, State), Parent),
                Parent ! {acceptance_result, self(), Result}
            end, [link, monitor]),
            State#{busy => Job#{pid => Pid, monitor => Ref}}
    end.

waiting(Services, #{project_id := Id}, Round) ->
    case loom_code_store:get(loom_code_services:store(Services), projects, Id) of
        {ok, #project{status = evaluating, acceptance = #{status := evaluating, round := Round}}} -> true;
        _ -> false
    end.

invalidate(State = #{busy := undefined}) -> State;
invalidate(State = #{busy := #{round := Round}}) ->
    case waiting(maps:get(options, State), State, Round) of
        true -> State;
        false -> stop_job(State), State#{busy => undefined}
    end.

finish(Result0, State = #{busy := Job = #{round := Round}, coordinator := C}) ->
    stop_job(State),
    %% Check the clock as well as the timer message: a result already queued in
    %% the mailbox must not win after the overall deadline has elapsed.
    Timely = case Job of #{deadline := Deadline} -> Deadline > now_ms(); _ -> true end,
    Result = case Timely of
        true -> Result0;
        false -> {error, acceptance_timeout}
    end,
    case waiting(maps:get(options, State), State, Round) of
        true -> _ = loom_code_project_coordinator:acceptance_result(C, Round, Result);
        false -> ok
    end,
    self() ! next,
    State#{busy => undefined}.

stop_job(#{busy := undefined}) -> ok;
stop_job(State = #{busy := Job}) ->
    case Job of
        #{pid := Pid, monitor := Ref} -> erlang:demonitor(Ref, [flush]), unlink(Pid), exit(Pid, kill);
        _ -> ok
    end,
    case maps:find(timer, Job) of {ok, Timer} -> erlang:cancel_timer(Timer); _ -> ok end,
    case maps:find(capacity_ref, Job) of {ok, Ref0} -> release(Ref0, State); _ -> ok end,
    ok.
%% Best effort, already silently ignored on failure -- so a slow or
%% unresponsive capacity manager (confirmed via direct reproduction: a
%% suspended capacity manager makes this take exactly the default
%% gen_server:call timeout, ~5s) must not be allowed to stall this call's
%% caller, notably terminate/2 stalling the whole supervision tree's
%% shutdown. Safe to bound tightly; see loom_code_capacity_manager:release/2.
release(Ref, State) ->
    Capacity = capacity(State),
    try _ = loom_code_services:capacity_call(Capacity, cancel, [Ref, 1000]), _ = loom_code_services:capacity_call(Capacity, release, [Ref, 1000]) catch _:_ -> ok end.
capacity(State) -> maps:get(capacity_manager, maps:get(options, State), loom_code_capacity_manager).
now_ms() -> erlang:monotonic_time(millisecond).

report_cost({ok, #{runtime := Runtime}}, State) -> report_runtime_cost(Runtime, State);
report_cost({error, {planner_execution_failed, Runtime}}, State) -> report_runtime_cost(Runtime, State);
report_cost(_, _) -> ok.
report_runtime_cost(Runtime, State) when is_map(Runtime) ->
    case maps:get(cost, Runtime, undefined) of
        Cost when is_number(Cost), Cost >= 0 ->
            Capacity = capacity(State),
            try _ = loom_code_services:capacity_call(Capacity, report_cost, [maps:get(project_id, State), Cost]) catch _:_ -> ok end;
        _ -> ok
    end;
report_runtime_cost(_, _) -> ok.

assess(Project, Round, Remaining, Config, Options, Parent) ->
    try
        %% Acceptance always sees the integrated target, never a worker worktree
        %% or the historical base_ref used by initial planning.
        RepoOptions = Options#{base_ref => maps:get(target_branch, Options, "main")},
        case loom_repository_context:open(RepoOptions) of
            {ok, Snapshot} ->
                {Package, Ids} = package(Options, Project, Round, Snapshot),
                Adapter = maps:get(adapter, Config, loom_planner_adapter_claude),
                AO = maps:merge(maps:get(adapter_options, Config, #{}), maps:with([context_server], Options)),
                Runtime = maps:get(runtime_options, AO, #{}),
                Bounded = AO#{repository_snapshot => Snapshot,
                    timeout_ms => min(Remaining, maps:get(timeout_ms, AO, Remaining)),
                    runtime_options => Runtime#{timeout_ms => min(Remaining, maps:get(timeout_ms, Runtime, Remaining))}},
                Raw = Adapter:assess(Package, Bounded),
                Parent ! {acceptance_cost, self(), Raw},
                case loom_repository_context:current(Snapshot) of
                    ok -> {assessment, Raw, Snapshot, lists:usort(Ids ++ repository_evidence(Raw, Snapshot))};
                    Error -> Error
                end;
            Error -> Error
        end
    catch
        throw:acceptance_evidence_too_large -> {error, acceptance_evidence_too_large};
        _:_ -> {error, acceptance_planning_failed}
    end.

package(Services, Project, Round, Snapshot) ->
    Id = Project#project.id,
    Tasks = lists:keysort(#task.id, loom_code_store:list_by(loom_code_services:store(Services), tasks, fun(T) -> T#task.project_id =:= Id end)),
    Items = lists:keysort(#context_item.event_id,
        loom_code_store:list_by(loom_code_services:store(Services), context_items, fun(I) -> I#context_item.project_id =:= Id end)),
    Answered = [I || I <- Items, I#context_item.kind =/= finding, I#context_item.answer =/= undefined],
    OperatorAnswered = [I || I <- Answered, I#context_item.planner_status =/= answered],
    Answers = [#{id => I#context_item.id, task_id => I#context_item.task_id, kind => I#context_item.kind,
                 data => I#context_item.data, answer => I#context_item.answer, resolved_by => I#context_item.resolved_by}
               || I <- OperatorAnswered],
    Merges = lists:keysort(#merge.at, loom_code_store:list_by(loom_code_services:store(Services), merges, fun(M) -> M#merge.project_id =:= Id end)),
    Evidence = lists:append([task_evidence(T) || T <- Tasks]) ++
        [#{id => <<"merge:", (M#merge.id)/binary>>, kind => merge, task_id => M#merge.task_id,
           data => loom_repair:bounded(#{source_branch => M#merge.source_branch, target_branch => M#merge.target_branch,
                    commit_sha => M#merge.commit_sha, status => M#merge.status, result => M#merge.result, at => M#merge.at})}
         || M <- Merges] ++
        [#{id => <<"context:", (I#context_item.id)/binary>>, kind => context_answer,
           data => loom_repair:bounded(#{request => I#context_item.data, answer => I#context_item.answer,
                                        resolved_by => I#context_item.resolved_by,
                                        planner_status => I#context_item.planner_status})} || I <- Answered],
    Shared = loom_code_services:context_call(Services, shared, [Id, Snapshot, 20]),
    Package = #{round => Round, objective => loom_objective:to_map(Project#project.objective_document),
        tasks => [loom_repair:task_map(T) || T <- Tasks], operator_answers => Answers,
        shared_context => Shared, evidence => Evidence,
        history_counts => [#{task_id => T#task.id, execution => length(T#task.execution_history),
            validation => length(T#task.validation_history), review => length(T#task.review_history),
            retained_per_history => 3} || T <- Tasks],
        repository_context => loom_repository_context:overview(Snapshot)},
    %% Keep the original objective and answers intact. Oversized essential
    %% context must escalate, rather than silently drop an operator constraint.
    case iolist_size(json:encode(Package)) =< 262144 of
        true -> {Package, [maps:get(id, E) || E <- Evidence]};
        false -> throw(acceptance_evidence_too_large)
    end.

task_evidence(T) ->
    lists:append([history_evidence(T, Kind, History) || {Kind, History} <-
        [{execution, T#task.execution_history}, {validation, T#task.validation_history}, {review, T#task.review_history}]]).
history_evidence(T, Kind, History) ->
    Count = length(History), Kept = min(Count, 3),
    Values = lists:nthtail(Count - Kept, History),
    [#{id => <<"task:", (T#task.id)/binary, ":", (atom_to_binary(Kind))/binary, ":", (integer_to_binary(N))/binary>>,
       task_id => T#task.id, kind => Kind, original_baseline => loom_repair:bounded(T#task.base_commit),
       data => loom_repair:bounded(history_value(Value))}
     || {N, Value} <- lists:zip(lists:seq(Count - Kept + 1, Count), Values)].
history_value({failed, Reason}) -> #{status => failed, result => Reason};
history_value(Value) -> Value.

repository_evidence({ok, #{planning_context := #{baseline_revision := Revision, tool_calls := Calls}}},
                    #{baseline_revision := Revision, files := Files}) when is_list(Calls) ->
    [<<"repository:", Path/binary>> || #{tool := <<"loom_read_file">>, status := ok,
        arguments := #{<<"path">> := Path}} <- Calls, is_binary(Path), maps:is_key(Path, Files)];
repository_evidence(_, _) -> [].
