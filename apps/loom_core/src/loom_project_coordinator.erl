%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Owns one fixed workflow graph. Business policies live in host operations.
%% Compact transient transaction/query heaps when idle. Keep process identity,
%% monitors, timers and command wake-up semantics; do not retire persisted runs.
-module(loom_project_coordinator).
-behaviour(gen_server).
-include_lib("loom_store/include/loom_store.hrl").
-export([start_link/4, get_status/1, get_task_pid/2, subscribe/2, needs_restart_reconciliation/1]).
-export([init/1, handle_call/3, handle_info/2, handle_cast/2]).
%% A run waiting on other runs (children, map items, service calls) polls them
%% every POLL_MS, backing off to MAX_POLL_MS while nothing changes. A change of
%% one of them wakes the poll at once (loom_workflow:wake/1), so the backoff
%% only bounds a missed wake-up.
-define(POLL_MS, 100).
-define(MAX_POLL_MS, 1000).
%% Signals held until their step waits (`wait_ms`), at most this many per run.
-define(MAX_HELD, 32).
-record(state, {project_sup, project, options, task_sup, task_pids = #{},
    task_status = #{}, task_deps = #{}, subscribers = [], polling = false,
    poll_ms = ?POLL_MS, poll_timer = undefined, held = []}).
start_link(Sup, P, T, O) -> gen_server:start_link(?MODULE, {Sup, P, T, O}, [{hibernate_after, 1000}]).
get_status(P) -> gen_server:call(P, get_status).
get_task_pid(P, Id) -> gen_server:call(P, {get_task_pid, Id}).
subscribe(P, Subscriber) -> gen_server:call(P, {subscribe, Subscriber}).
needs_restart_reconciliation(#project{status = S, planning_context = #{workflow := _}}) ->
    lists:member(S, [active, cancelling]);
needs_restart_reconciliation(_) -> false.
init({Sup, P, Tasks, O}) ->
    Store = loom_services:store(O),
    {Project, Bootstrap, _} = case loom_store:get(Store, projects, P#project.id) of
        %% A run released from a definition hold is stored but never started;
        %% its first start creates its tasks, also when it resumes after a crash.
        {ok, Stored = #project{status = active, planning_context = #{workflow := #{hold := #{status := released, started := false} = Hold} = SW}}} ->
            Fresh = [admitted(T) || T <- loom_workflow:tasks(Stored)],
            FreshStatuses = maps:from_list([{T#task.id, T#task.status} || T <- Fresh]),
            Started = Stored#project{planning_context = #{workflow => maps:remove(rewind_seed, SW#{hold => Hold#{started => true}})}},
            {loom_workflow:save(Started, FreshStatuses, O, workflow_started, #{},
                [{tasks, T} || T <- Fresh] ++ loom_rewind:journal_writes(Started, Store)),
                [{resume, T} || T <- Fresh], none};
        {ok, Stored} -> loom_continuation:bootstrap(Stored, O);
        _ ->
            Admitted = [admitted(T) || T <- Tasks],
            Statuses = maps:from_list([{T#task.id, T#task.status} || T <- Admitted]),
            #{workflow := PW} = P#project.planning_context,
            Unseeded = P#project{planning_context = #{workflow => maps:remove(rewind_seed, PW)}},
            {loom_workflow:save(Unseeded, Statuses, O, workflow_submitted, #{},
                [{tasks, T} || T <- Admitted] ++ loom_rewind:journal_writes(Unseeded, Store)),
                [{resume, T} || T <- Admitted], none}
    end,
    W = loom_workflow:metadata(Project),
    loom_clock:send_at(maps:get(deadline, W), self(), workflow_deadline),
    self() ! {bootstrap, Bootstrap},
    %% Declared child steps, or a restored step waiting on runtime children, poll.
    Polling = lists:any(fun(#{kind := Kind}) -> lists:member(Kind, [child, map, service]) end, maps:get(steps, maps:get(definition, W)))
        orelse lists:member(waiting_children, maps:values(maps:get(statuses, W)))
        orelse loom_children:any_child_waiting(Project, O),
    loom_remote_wake:follow(Project#project.id),
    Timer = case Polling of
        true -> erlang:send_after(?POLL_MS, self(), child_poll);
        false -> undefined
    end,
    {ok, #state{project_sup = Sup, project = Project, options = O,
        task_status = maps:get(statuses, W), polling = Polling, poll_timer = Timer}}.
%% A signal with `wait_ms` that comes before its step waits is held, without a
%% reply, and tried again each time a step of the run changes status: the step
%% reaching its wait (delivered), finishing (wait_closed) or the run ending
%% (workflow_not_active) answers it, as the time running out does with the refusal it last
%% had. Holding it here, where the run changes, gives it the step's first wait
%% before anything else can answer it. A run whose process ends answers its held
%% callers by their exit (loom_control:ask/6 asks again).
handle_call({workflow_command, signal, _, #{wait_ms := Wait}} = Request, From, State) when Wait > 0 ->
    case call(Request, From, State) of
        {reply, {error, #{code := signal_not_waiting}} = Refused, Next} when length(Next#state.held) < ?MAX_HELD ->
            Ref = make_ref(),
            Held = #{ref => Ref, from => From, request => Request, refused => Refused,
                timer => erlang:send_after(Wait, self(), {held_expired, Ref}), seen => Next#state.task_status},
            {noreply, Next#state{held = Next#state.held ++ [Held]}};
        Other -> retry_held(Other)
    end;
handle_call(Request, From, State) -> retry_held(call(Request, From, State)).

handle_info({held_expired, Ref}, State) ->
    case lists:partition(fun(#{ref := R}) -> R =:= Ref end, State#state.held) of
        {[#{from := From, refused := Refused}], Rest} ->
            gen_server:reply(From, Refused),
            {noreply, State#state{held = Rest}};
        _ -> {noreply, State}
    end;
handle_info(Message, State) -> retry_held(info(Message, State)).

retry_held({reply, Reply, S}) -> {reply, Reply, retry_held(S)};
retry_held({noreply, S}) -> {noreply, retry_held(S)};
retry_held(S = #state{held = []}) -> S;
retry_held(S = #state{held = Held}) ->
    lists:foldl(fun(H = #{seen := Seen}, Acc) when Seen =:= Acc#state.task_status ->
            Acc#state{held = Acc#state.held ++ [H]};
        (H = #{from := From, request := Request, timer := Timer}, Acc) ->
            case call(Request, From, Acc) of
                {reply, {error, #{code := signal_not_waiting}} = Refused, Next} ->
                    Next#state{held = Next#state.held ++ [H#{refused => Refused, seen => Next#state.task_status}]};
                {reply, Reply, Next} ->
                    _ = erlang:cancel_timer(Timer),
                    gen_server:reply(From, Reply),
                    Next;
                {noreply, Next} -> Next#state{held = Next#state.held ++ [H]}
            end
    end, S#state{held = []}, Held);
retry_held(Other) -> Other.

%% Pause and unpause without an expected revision act on whatever the run's
%% revision is: one that moved on while committing (a step's own progress) is
%% tried again rather than refused. A refused save committed nothing.
call({workflow_command, Type, Context, Command}, From, State = #state{options = #{profile := embedded}})
        when (Type =:= pause orelse Type =:= unpause orelse Type =:= resolve_step orelse Type =:= reschedule_timer
                 orelse Type =:= set_breakpoints orelse Type =:= answer
                 orelse Type =:= signal orelse Type =:= cancel),
             not is_map_key(expected_revision, Command) ->
    unrevised({workflow_command_once, Type, Context, Command}, From, State, 5);
call({Tag, Type, Context, Command}, _, State = #state{options = #{profile := embedded}})
        when Tag =:= workflow_command; Tag =:= workflow_command_once ->
    {ok, Current} = loom_store:get(loom_services:store(State#state.options), projects, (State#state.project)#project.id),
    case loom_workflow:prepare_command(Type, Current, Context, Command, State#state.options) of
        {ok, Reply, _, replay} -> {reply, {ok, Reply}, State};
        {ok, Reply, Project, Action} ->
            case Action of
                {signal, Id, Value} ->
                    Statuses = (maps:get(statuses, loom_workflow:metadata(Project)))#{Id => completed},
                    Audit = (command_audit(Context, Command))#{<<"step_id">> => maps:get(step_id, Command),
                        <<"signal_name">> => maps:get(signal_name, Command, loom_journal:answer_signal())},
                    try gen_statem:call(maps:get(Id, State#state.task_pids),
                            {signal_commit, Value, Project, Statuses, Audit}) of
                        {ok, Updated} -> {reply, {ok, Reply}, workflow_status(Updated, Statuses, State)};
                        Error -> {reply, Error, State}
                    catch error:stale_revision -> {reply, loom_workflow:error_result(stale_revision), State} end;
                {resolve_uncertain, _, _, _, _} = Resolve ->
                    case loom_reconciler:resolve(Project, State#state.options, Context, Command, Resolve) of
                        {ok, Updated} -> {reply, {ok, Reply}, State#state{project = Updated}};
                        Error -> {reply, Error, State}
                    end;
                {resolve, Id, Outcome, Output} ->
                    Statuses = (maps:get(statuses, loom_workflow:metadata(Project)))#{Id => Outcome},
                    Audit = (command_audit(Context, Command))#{<<"step_id">> => maps:get(step_id, Command),
                        <<"outcome">> => atom_to_binary(Outcome), <<"reason">> => maps:get(reason, Command)},
                    try gen_statem:call(maps:get(Id, State#state.task_pids),
                            {resolve_commit, Outcome, Output, Project, Statuses, Audit}) of
                        {ok, Updated} -> {reply, {ok, Reply}, workflow_status(Updated, Statuses, State)};
                        Error -> {reply, Error, State}
                    catch error:stale_revision -> {reply, loom_workflow:error_result(stale_revision), State} end;
                {breakpoints, List} ->
                    W = loom_workflow:metadata(Project),
                    Audit = (command_audit(Context, Command))#{<<"breakpoints">> => length(List)},
                    paused_reply(Reply, State, fun() ->
                        loom_workflow:save(Project#project{planning_context = #{workflow => W#{breakpoints => List}}},
                            maps:get(statuses, W), State#state.options, workflow_breakpoints_set, Audit, [])
                    end);
                {reschedule, Id, Deadline} ->
                    Statuses = maps:get(statuses, loom_workflow:metadata(Project)),
                    Audit = (command_audit(Context, Command))#{<<"step_id">> => maps:get(step_id, Command),
                        <<"reason">> => maps:get(reason, Command), <<"deadline_unix_ms">> => Deadline},
                    try gen_statem:call(maps:get(Id, State#state.task_pids),
                            {reschedule_commit, Deadline, Project, Statuses, Audit}) of
                        {ok, Updated} -> {reply, {ok, Reply#{deadline_unix_ms => Deadline}},
                            workflow_status(Updated, Statuses, State)};
                        Error -> {reply, Error, State}
                    catch error:stale_revision -> {reply, loom_workflow:error_result(stale_revision), State} end;
                {gate, Id, Decision} ->
                    Status = case Decision of approve -> completed; reject -> rejected end,
                    Statuses = (maps:get(statuses, loom_workflow:metadata(Project)))#{Id => Status},
                    Audit = (command_audit(Context, Command))#{
                        <<"gate_id">> => maps:get(gate_id, Command),
                        <<"candidate_digest">> => maps:get(candidate_digest, Command),
                        <<"evidence_digest">> => maps:get(evidence_digest, Command),
                        <<"policy_version">> => maps:get(policy_version, Command),
                        <<"receipt_ref">> => maps:get(receipt_ref, Command),
                        <<"decision">> => atom_to_binary(Decision)},
                    case gen_statem:call(maps:get(Id, State#state.task_pids),
                            {gate_commit, Decision, Project, Statuses, Audit}) of
                        {ok, Updated} ->
                            Next = workflow_status(Updated, Statuses, State),
                            {reply, {ok, Reply}, Next};
                        {error, #{code := stale_revision}} = Stale -> {reply, Stale, State};
                        _ -> {reply, loom_workflow:error_result(gate_not_waiting), State}
                    end;
                cancel_admission ->
                    Audit = (command_audit(Context, Command, Project))#{<<"reason">> => maps:get(reason, Command)},
                    case loom_admission_hold:cancel(Project, State#state.options, Audit) of
                        {ok, Saved} -> {reply, {ok, Reply}, State#state{project = Saved,
                            task_status = maps:get(statuses, loom_workflow:metadata(Saved))}};
                        Error -> {reply, Error, State}
                    end;
                pause ->
                    W = loom_workflow:metadata(Project),
                    Pause = #{command_id => maps:get(command_id, Command), reason => maps:get(reason, Command),
                        actor_id => maps:get(id, maps:get(actor, Context)), paused_at_unix_ms => loom_clock:now_ms()},
                    Audit = (command_audit(Context, Command))#{<<"reason">> => maps:get(reason, Command)},
                    Options = State#state.options,
                    paused_reply(Reply, State, fun() ->
                        loom_store:transaction(loom_services:store(Options), fun() ->
                            loom_workflow:save(Project#project{planning_context = #{workflow => W#{pause => Pause}}},
                                maps:get(statuses, W), Options, workflow_paused, Audit, loom_remote:park(Project, Options))
                        end)
                    end);
                unpause ->
                    Audit = (command_audit(Context, Command))#{<<"reason">> => maps:get(reason, Command)},
                    paused_reply(Reply, State, fun() -> unpause(Project, Audit, State) end);
                stop ->
                    try stop_workflow(State#state{project = Project}, cancelled, maps:get(reason, Command), command_audit(Context, Command, Project)) of
                        Next -> {reply, {ok, Reply}, Next}
                    catch
                        error:stale_revision -> {reply, loom_workflow:error_result(stale_revision), State};
                        error:{transaction_aborted, {stale_revision, _}} ->
                            {reply, loom_workflow:error_result(stale_revision), State}
                    end
            end;
        Error -> {reply, Error, State}
    end;
%% Flow control superseded this run (cancel_in_progress). Internal, not a command.
call({flow_cancel, Reason}, _, S = #state{project = P}) ->
    case P#project.status of
        active ->
            %% Not stopped (the store failed): loom_flow asks again.
            try stop_workflow(S, cancelled, Reason) of Next -> {reply, ok, Next}
            catch error:_ -> {reply, {error, not_stopped}, S} end;
        suspended ->
            case loom_flow:cancel_suspended(S#state.options, P#project.id, Reason) of
                {ok, Saved} -> {reply, ok, S#state{project = Saved,
                    task_status = maps:get(statuses, loom_workflow:metadata(Saved))}};
                unchanged -> {reply, ok, S}
            end;
        _ -> {reply, ok, S}
    end;
call(get_status, _, S) ->
    {reply, #{project => S#state.project, task_status => S#state.task_status,
        task_pids => S#state.task_pids, task_deps => S#state.task_deps}, S};
call({get_task_pid, Id}, _, S) -> {reply, maps:get(Id, S#state.task_pids), S};
call({subscribe, P}, _, S) ->
    monitor(process, P), {reply, ok, S#state{subscribers = lists:usort([P | S#state.subscribers])}};
call(_, _, S) -> {reply, {error, unknown_call}, S}.
handle_cast(_, S) -> {noreply, S}.
info({bootstrap, Tasks}, S) ->
    Sup = find_sibling(S#state.project_sup, loom_task_sup),
    Pids = maps:from_list([begin
        T = unwrap(Spec),
        {ok, Pid} = case Spec of
            {resume, _} -> loom_task_sup:start_task(Sup, {resume, T}, self(), S#state.options);
            _ -> loom_task_sup:start_task(Sup, T, self(), S#state.options)
        end,
        {T#task.id, Pid}
    end || Spec <- Tasks]),
    Deps = maps:from_list([{T#task.id, T#task.dependencies} || Spec <- Tasks, T <- [unwrap(Spec)]]),
    %% Explicit continuation may restore only already-completed tasks. They do
    %% not emit a new status transition, so settle the workflow at bootstrap too.
    Ready = S#state{task_sup = Sup, task_pids = Pids, task_deps = Deps},
    {noreply, workflow_status(Ready#state.project, Ready#state.task_status, Ready)};
info(workflow_deadline, S = #state{project = #project{status = active}}) ->
    {noreply, stop_workflow(S, failed, <<"deadline_exceeded">>)};
info(child_poll, S0) ->
    S = unschedule(S0),
    Actions = loom_children:tick(S#state.project, S#state.options)
        ++ loom_children:waiting_runtime(S#state.project, S#state.options),
    lists:foreach(fun
        ({Id, {join_ready, Results}}) ->
            _ = gen_statem:call(maps:get(Id, S#state.task_pids), {join_ready, Results});
        ({Id, any_child_ready}) ->
            _ = gen_statem:call(maps:get(Id, S#state.task_pids), any_child_ready);
        ({Id, {Status, Output}}) ->
            _ = gen_statem:call(maps:get(Id, S#state.task_pids), {child_join, Status, Output})
    end, Actions),
    {ok, Current} = loom_store:get(loom_services:store(S#state.options), projects, (S#state.project)#project.id),
    W = loom_workflow:metadata(Current),
    Pending = lists:any(fun
        (#{kind := Kind, id := Id}) when Kind =:= child; Kind =:= map; Kind =:= service ->
            not loom_workflow:terminal(maps:get(maps:get(Id, maps:get(task_ids, W)), maps:get(statuses, W)));
        (_) -> false
    end, maps:get(steps, maps:get(definition, W)))
        orelse lists:member(waiting_children, maps:values(maps:get(statuses, W)))
        orelse loom_children:any_child_waiting(Current, S#state.options),
    Continue = Pending andalso lists:member(Current#project.status, [active, cancelling]),
    Ms = case Actions of [] -> min(S#state.poll_ms * 2, ?MAX_POLL_MS); _ -> ?POLL_MS end,
    Timer = case Continue of
        true -> erlang:send_after(Ms, self(), child_poll);
        false -> undefined
    end,
    {noreply, S#state{polling = Continue, poll_ms = Ms, poll_timer = Timer}};
%% A run this one waits on (or this run) changed: poll now, then soon again,
%% in case the change was announced before its commit.
info({loom_remote_wake, run_changed}, S = #state{polling = true}) ->
    self() ! child_poll,
    {noreply, (unschedule(S))#state{poll_ms = ?POLL_MS div 2}};
%% A step that starts waiting on runtime children starts the poll if idle.
info({task_status, _, waiting_children} = Message, S = #state{polling = false}) ->
    self() ! child_poll,
    info(Message, S#state{polling = true, poll_ms = ?POLL_MS div 2});
info({task_status, Id, Status}, S0) ->
    %% So does a step that starts a wait_any with child branches.
    S = case Status =:= waiting_signal andalso S0#state.polling =:= false
            andalso loom_children:any_child_waiting(S0#state.project, S0#state.options) of
        true -> self() ! child_poll, S0#state{polling = true, poll_ms = ?POLL_MS div 2};
        false -> S0
    end,
    case maps:get(Id, S#state.task_status, undefined) of
        Status ->
            %% Another step's commit may already have refreshed this status in
            %% our projection. Its own notification still must reach admission.
            lists:foreach(fun(P) -> P ! {task_status, Id, Status} end, S#state.subscribers),
            {noreply, S};
        _ ->
            Next = workflow_status(S#state.project, (S#state.task_status)#{Id => Status}, S),
            CurrentStatus = maps:get(Id, Next#state.task_status),
            lists:foreach(fun(P) -> P ! {task_status, Id, CurrentStatus} end, S#state.subscribers),
            {noreply, Next}
    end;
info({'DOWN', _, process, P, _}, S) -> {noreply, S#state{subscribers = lists:delete(P, S#state.subscribers)}};
info(_, S) -> {noreply, S}.
%% A rewound run's reused step starts settled; every other step starts waiting.
admitted(T = #task{status = Status}) when Status =:= completed; Status =:= skipped -> T;
admitted(T) -> T#task{status = waiting_dependencies}.
unwrap({resume, T}) -> T;
unwrap(T) -> T.
find_sibling(Sup, Id) ->
    {Id, Pid, _, _} = lists:keyfind(Id, 1, supervisor:which_children(Sup)), Pid.
evaluate_readiness(S = #state{project = #project{status = active}}) ->
    maps:foreach(fun(Id, Pid) ->
        case maps:get(Id, S#state.task_status, undefined) of
            waiting_dependencies ->
                %% A skipped dependency is settled without output, so branches can join.
                case lists:all(fun(D) -> lists:member(maps:get(D, S#state.task_status, undefined), [completed, skipped]) end,
                    maps:get(Id, S#state.task_deps)) of
                    true -> mark_workflow_ready(Id, Pid, S); false -> ok
                end;
            _ -> ok
        end
    end, S#state.task_pids), S;
evaluate_readiness(S) -> S.

unrevised(Call, From, State, Tries) ->
    case call(Call, From, State) of
        {reply, {error, #{code := stale_revision}}, Same} when Tries > 1 -> unrevised(Call, From, Same, Tries - 1);
        Reply -> Reply
    end.

%% Pause and unpause commit through `Save`; a concurrent change of the run
%% answers stale_revision, as for other commands.
paused_reply(Reply, State, Save) ->
    try Save() of
        Saved ->
            %% Sync as after a step's commit: a step that finished just before
            %% this commit is already in Saved, so its own notification will
            %% find nothing changed, and the run must finish here.
            Next = workflow_status(Saved, maps:get(statuses, loom_workflow:metadata(Saved)), State),
            {reply, {ok, Reply}, ready_again(Next)}
    catch
        error:stale_revision -> {reply, loom_workflow:error_result(stale_revision), State};
        error:{transaction_aborted, {stale_revision, _}} -> {reply, loom_workflow:error_result(stale_revision), State}
    end.

%% Unpause: drop the pause, then resume every step that yielded at a paused
%% call (it waits for loom_journal:pause_signal/0), as a signal would.
unpause(Project, Audit, State) ->
    W = loom_workflow:metadata(Project),
    Options = State#state.options,
    Saved0 = loom_store:transaction(loom_services:store(Options), fun() ->
        loom_workflow:save(Project#project{planning_context = #{workflow => maps:remove(pause, W)}},
            maps:get(statuses, W), Options, workflow_unpaused, Audit, loom_remote:unpark(Project, Options))
    end),
    %% Remote attempts parked by the pause are offered again: wake waiting workers.
    loom_remote_wake:notify(maps:get(instance_id, Options), maps:get(scope, maps:get(context, W))),
    Signal = loom_journal:pause_signal(),
    lists:foldl(fun({Id, Pid}, Saved) ->
        case maps:get(Id, maps:get(statuses, loom_workflow:metadata(Saved)), none) of
            waiting_signal ->
                T = loom_task:get_task(Pid),
                case loom_signal:yield_signal(T) =:= Signal of
                    true ->
                        Statuses = maps:get(statuses, loom_workflow:metadata(Saved)),
                        case gen_statem:call(Pid, {signal_commit, null, Saved, Statuses, Audit#{<<"step_id">> => Id}}) of
                            {ok, Updated} -> Updated;
                            _ -> Saved
                        end;
                    false -> Saved
                end;
            _ -> Saved
        end
    end, Saved0, maps:to_list(State#state.task_pids)).

%% Held steps are dispatched again: the scheduler hears that each is ready.
ready_again(State) ->
    [P ! {task_status, Id, ready} || {Id, ready} <- maps:to_list(State#state.task_status), P <- State#state.subscribers],
    State.

command_audit(Context, Command) ->
    #{<<"actor_id">> => maps:get(id, maps:get(actor, Context)),
      <<"command_id">> => maps:get(command_id, Command),
      <<"expected_revision">> => maps:get(expected_revision, Command, null)}.

%% For commits that compare the revision in the audit: a delivery without one
%% acts on the revision it was prepared on.
command_audit(Context, Command, Project) ->
    command_audit(Context, maps:merge(#{expected_revision => maps:get(revision, loom_workflow:metadata(Project))}, Command)).

stop_workflow(State, Target, Reason) -> stop_workflow(State, Target, Reason, #{}).
stop_workflow(State, Target, Reason, Audit) ->
    Store = loom_services:store(State#state.options),
    Saved = loom_store:transaction(Store, fun() ->
        {ok, Current} = loom_store:get(Store, projects, (State#state.project)#project.id),
        P = case maps:find(<<"expected_revision">>, Audit) of
            error -> Current;
            {ok, Revision} ->
                case maps:get(revision, loom_workflow:metadata(Current)) =:= Revision of
                    true -> State#state.project; false -> error(stale_revision)
                end
        end,
        W = loom_workflow:metadata(P),
        Updated = P#project{status = cancelling, planning_context = #{workflow => W#{stop_target => Target}}},
        loom_workflow:save(Updated, maps:get(statuses, W), State#state.options,
            workflow_stopping, Audit#{<<"reason">> => Reason})
    end),
    loom_children:cancel_runtime(Saved, State#state.options),
    Next = State#state{project = Saved},
    cancel_workflow_tasks(Next), Next.
cancel_workflow_tasks(State) ->
    Scheduler = find_sibling(State#state.project_sup, loom_scheduler),
    gen_server:cast(Scheduler, {cancel_workflow, maps:keys(State#state.task_pids)}).

unschedule(S = #state{poll_timer = undefined}) -> S;
unschedule(S = #state{poll_timer = Timer}) ->
    _ = erlang:cancel_timer(Timer),
    S#state{poll_timer = undefined}.

workflow_status(Project, _Statuses, State) ->
    Store = loom_services:store(State#state.options),
    {Updated, Stop, CurrentStatuses, Before} = loom_store:transaction(Store, fun() ->
        {ok, Current} = loom_store:get(Store, projects, Project#project.id),
        Statuses = maps:get(statuses, loom_workflow:metadata(Current)),
        {Saved, ShouldStop} = loom_workflow:sync(Current, Statuses, State#state.options),
        {Saved, ShouldStop, Statuses, Current#project.status}
    end),
    Next = State#state{project = Updated, task_status = CurrentStatuses},
    %% The status is committed now: wake whoever waits on this run.
    case Before =/= Updated#project.status of
        true -> loom_workflow:wake(Updated);
        false -> ok
    end,
    %% A run that stops because a step failed or was rejected (or that ends so at
    %% once) stops its runtime children and half-started successors, as a cancel
    %% does (stop_workflow/4). A suspended run may still resume: it keeps them.
    Ended = Before =/= Updated#project.status andalso
        lists:member(Updated#project.status, [failed, rejected, cancelled]),
    case Stop orelse Ended of
        true -> loom_children:cancel_runtime(Updated, State#state.options);
        false -> ok
    end,
    case Stop of true -> cancel_workflow_tasks(Next); false -> ok end,
    evaluate_readiness(Next).

mark_workflow_ready(Id, Pid, State = #state{project = P}) ->
    case loom_condition:evaluate(P, loom_workflow:step(P, Id), State#state.options) of
        run -> mark_eligible(Id, Pid, State);
        {skip, Condition} -> gen_statem:call(Pid, {skip, Condition})
    end.

mark_eligible(Id, Pid, #state{project = P, options = #{profile := embedded} = Options}) ->
    case loom_workflow:step(P, Id) of
        #{kind := gate} ->
            case loom_workflow:gate(P, Id, Options) of
                {error, _} -> gen_statem:call(Pid, operation_denied);
                _ -> loom_task:mark_ready_async(Pid)
            end;
        _ -> loom_task:mark_ready_async(Pid)
    end;
mark_eligible(_, Pid, _) -> loom_task:mark_ready_async(Pid).
