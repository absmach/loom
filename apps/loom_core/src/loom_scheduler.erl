%% Generic operation admission and supervised execution. No repository/runtime policy.
-module(loom_scheduler).
-behaviour(gen_server).
-include_lib("loom_store/include/loom_store.hrl").
-export([start_link/3, status/1, cancel/4, init/1, handle_call/3, handle_cast/2, handle_info/2]).
-record(state, {project_sup, project, coordinator, options, pending = #{}, workers = #{}}).
start_link(Sup, P, O) -> gen_server:start_link(?MODULE, {Sup, P, O}, []).
status(P) -> gen_server:call(P, status).
cancel(P, Id, Actor, Reason) -> gen_server:call(P, {cancel, Id, Actor, Reason}).
init({Sup, P, O}) -> self() ! bootstrap, {ok, #state{project_sup = Sup, project = P, options = O}}.
handle_call(status, _, S) -> {reply, #{pending => S#state.pending, workers => S#state.workers}, S};
handle_call({cancel, Id, _, _}, _, S) -> {reply, ok, cancel_step(Id, S)};
handle_call(_, _, S) -> {reply, {error, unknown_call}, S}.
handle_cast({cancel_workflow, Ids}, S) -> {noreply, lists:foldl(fun cancel_step/2, S, Ids)};
handle_cast(_, S) -> {noreply, S}.
handle_info(bootstrap, S) ->
    Owner = sibling(S, loom_project_coordinator),
    ok = loom_project_coordinator:subscribe(Owner, self()),
    #{task_status := Statuses} = loom_project_coordinator:get_status(Owner),
    maps:foreach(fun(Id, ready) -> self() ! {task_status, Id, ready}; (_, _) -> ok end, Statuses),
    {noreply, S#state{coordinator = Owner}};
handle_info({task_status, Id, ready}, S) -> {noreply, request(Id, S)};
handle_info({capacity_granted, Ref, Id}, S) ->
    case maps:get(Id, S#state.pending, undefined) of
        #{ref := Ref} = Entry -> {noreply, dispatch(Id, Entry, S)};
        _ -> capacity(S, release, [Ref]), {noreply, S}
    end;
handle_info({capacity_denied, Ref, Id, _}, S) ->
    case maps:get(Id, S#state.pending, undefined) of
        #{ref := Ref} = E ->
            finish(E, denied, #{}, S), gen_statem:call(maps:get(task_pid, E), operation_denied),
            {noreply, S#state{pending = maps:remove(Id, S#state.pending)}};
        _ -> {noreply, S}
    end;
handle_info({worker_completed, Pid, Result}, S) -> {noreply, completed(Pid, Result, S)};
handle_info({'DOWN', _, process, Pid, Reason}, S) -> {noreply, completed(Pid, {error, Reason}, S)};
handle_info(_, S) -> {noreply, S}.
request(Id, S) ->
    Busy = maps:is_key(Id, S#state.pending) orelse lists:any(fun(E) -> maps:get(task_id, E) =:= Id end, maps:values(S#state.workers)),
    case active(S) andalso not Busy of
        false -> S;
        true ->
            Pid = loom_project_coordinator:get_task_pid(S#state.coordinator, Id),
            T = loom_task:get_task(Pid),
            case T#task.status of
                ready ->
                    EId = loom_store:next_id(store(S), "execution"),
                    Now = erlang:system_time(millisecond),
                    E = #execution{id = EId, project_id = T#task.project_id, task_id = Id,
                        status = queued, queued_at = Now, heartbeat_at = Now},
                    ok = loom_store:put(store(S), executions, E),
                    Entry = #{execution_id => EId, task_id => Id, task_pid => Pid},
                    case capacity(S, request, [T#task.project_id, Id, T#task.requested_by, T#task.priority, self()]) of
                        {granted, Ref} -> dispatch(Id, Entry#{ref => Ref}, S);
                        {queued, Ref} -> S#state{pending = (S#state.pending)#{Id => Entry#{ref => Ref}}};
                        {denied, _} -> finish(Entry, denied, #{}, S), gen_statem:call(Pid, operation_denied), S
                    end;
                _ -> S
            end
    end.
dispatch(Id, Entry, S) ->
    Next = S#state{pending = maps:remove(Id, S#state.pending)},
    Pid = maps:get(task_pid, Entry), T = loom_task:get_task(Pid),
    case active(S) andalso T#task.status =:= ready of
        false -> capacity(S, release, [maps:get(ref, Entry)]), finish(Entry, cancelled, #{}, S), Next;
        true ->
            case envelope(T, maps:get(execution_id, Entry), S) of
                {error, _} ->
                    finish(Entry, failed, #{}, S), gen_statem:call(Pid, operation_denied),
                    capacity(S, release, [maps:get(ref, Entry)]), Next;
                {ok, Envelope} ->
                    ok = loom_task:start_running(Pid),
                    %% Persist the exact effect intent BEFORE invoking external code.
                    %% A restart suspends this attempt; it never blindly dispatches it again.
                    {ok, Intent} = loom_store:get(store(S), executions, maps:get(execution_id, Entry)),
                    ok = loom_store:put(store(S), executions, Intent#execution{status = running,
                        started_at = erlang:system_time(millisecond), result = #{intent => Envelope}}),
                    ok = loom_store:sync(store(S)),
                    Options = #{workflow_options => S#state.options, execution_id => maps:get(execution_id, Entry), completion_owner => self()},
                    case loom_worker_sup:start_worker(sibling(S, loom_worker_sup), loom_operation, Envelope, Options) of
                        {ok, Worker} ->
                            Monitor = monitor(process, Worker),
                            Next#state{workers = (Next#state.workers)#{Worker => Entry#{monitor => Monitor, effect => maps:get(effect, Envelope)}}};
                        {error, Reason} ->
                            finish(Entry, uncertain, #{}, S), loom_task:fail_running(Pid, Reason),
                            capacity(S, release, [maps:get(ref, Entry)]), Next
                    end
            end
    end.
completed(Pid, Result, S) ->
    case maps:take(Pid, S#state.workers) of
        error -> S;
        {E, Rest} ->
            demonitor(maps:get(monitor, E), [flush]),
            Task = maps:get(task_pid, E),
            case Result of
                {ok, #{operation_result := R} = Details} ->
                    Outcome = case maps:get(outcome, R) of completed -> completed; failed -> failed; cancelled -> cancelled; _ -> uncertain end,
                    finish(E, Outcome, Details, S), ok = loom_task:complete_running(Task, Details);
                {error, Reason} -> finish(E, uncertain, #{}, S), ok = loom_task:fail_running(Task, Reason)
            end,
            _ = loom_worker_sup:stop_worker(sibling(S, loom_worker_sup), Pid),
            capacity(S, release, [maps:get(ref, E)]), S#state{workers = Rest}
    end.
cancel_step(Id, S) ->
    Matches = [{Pid, E} || {Pid, E} <- maps:to_list(S#state.workers), maps:get(task_id, E) =:= Id],
    case Matches of
        [{Pid, E}] ->
            demonitor(maps:get(monitor, E), [flush]),
            _ = loom_worker_sup:stop_worker(sibling(S, loom_worker_sup), Pid),
            case maps:get(effect, E) of
                read_only -> ok = loom_task:cancel(maps:get(task_pid, E)), finish(E, cancelled, #{}, S);
                _ -> ok = loom_task:fail_running(maps:get(task_pid, E), interrupted_effect), finish(E, uncertain, #{}, S)
            end,
            capacity(S, release, [maps:get(ref, E)]), S#state{workers = maps:remove(Pid, S#state.workers)};
        [] ->
            case maps:take(Id, S#state.pending) of
                {E, Rest} ->
                    Ref = maps:get(ref, E),
                    case capacity(S, cancel, [Ref]) of ok -> ok; _ -> capacity(S, release, [Ref]) end,
                    %% No worker has been invoked for a queued attempt, so there
                    %% is no external effect to reconcile regardless of its class.
                    ok = loom_task:cancel(maps:get(task_pid, E)), finish(E, cancelled, #{}, S),
                    S#state{pending = Rest};
                error -> ok = loom_task:cancel(loom_project_coordinator:get_task_pid(S#state.coordinator, Id)), S
            end
    end.
finish(Entry, Status, Result, S) ->
    {ok, E} = loom_store:get(store(S), executions, maps:get(execution_id, Entry)),
    Now = erlang:system_time(millisecond),
    Duration = case E#execution.started_at of undefined -> undefined; Started -> max(0, Now - Started) end,
    ok = loom_store:put(store(S), executions, E#execution{status = Status, finished_at = Now,
        heartbeat_at = Now, duration_ms = Duration, result = maps:merge(E#execution.result, Result)}),
    loom_store:sync(store(S)).
envelope(T, EId, S) ->
    P = S#state.project, W = loom_workflow:metadata(P), Step = loom_workflow:step(P, T#task.id),
    Ids = maps:get(task_ids, W),
    Input = #{<<"workflow">> => maps:get(input, maps:get(submission, W)), <<"step">> => maps:get(input, Step),
        <<"dependencies">> => maps:from_list([{D, loom_workflow:output(Dep)} || D <- maps:get(dependencies, Step),
            {ok, Dep} <- [loom_store:get(store(S), tasks, maps:get(D, Ids))]])},
    case loom_protocol:digest(payload, #{schema_version => 1, value => Input}) of
        {ok, Digest} ->
            Entry = maps:get({maps:get(operation, Step), maps:get(operation_version, Step)}, maps:get(operations, S#state.options)),
            {ok, (loom_workflow:envelope(P, T, EId))#{input => Input, input_digest => Digest, effect => maps:get(effect, Entry)}};
        _ -> {error, input_limit_exceeded}
    end.
active(S) ->
    case loom_store:get(store(S), projects, (S#state.project)#project.id) of {ok, #project{status = active}} -> true; _ -> false end.
store(S) -> loom_services:store(S#state.options).
capacity(S, Method, Args) -> loom_services:capacity_call(maps:get(capacity_manager, S#state.options), Method, Args).
sibling(S, Name) -> {Name, Pid, _, _} = lists:keyfind(Name, 1, supervisor:which_children(S#state.project_sup)), Pid.
