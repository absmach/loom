%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Generic operation admission and supervised execution. No repository/runtime policy.
%% Compact transient transaction/query heaps when idle. Keep process identity,
%% monitors, timers and command wake-up semantics; do not retire persisted runs.
-module(loom_scheduler).
-behaviour(gen_server).
-include_lib("loom_store/include/loom_store.hrl").
-export([start_link/3, status/1, cancel/4, init/1, handle_call/3, handle_cast/2, handle_info/2]).
%% `throttled`: steps waiting for their rate limits, with the retry timer, or for room
%% (loom_admission_queue). `asked`: the step told that there is room now.
-record(state, {project_sup, project, coordinator, options, pending = #{}, workers = #{}, throttled = #{}, asked = none}).
start_link(Sup, P, O) -> gen_server:start_link(?MODULE, {Sup, P, O}, [{hibernate_after, 1000}]).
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
    {noreply, attach(S#state{coordinator = Owner})};
handle_info({task_status, Id, ready}, S) -> {noreply, request(Id, S)};
handle_info({rate_retry, Id}, S) -> {noreply, request(Id, throttled(maps:remove(Id, S#state.throttled), S))};
handle_info({room, Id}, S) ->
    Next = request(Id, throttled(maps:remove(Id, S#state.throttled), S#state{asked = Id})),
    {noreply, Next#state{asked = none}};
%% Limiters changed: every waiting step asks again now.
handle_info(rate_limits_changed, S) ->
    maps:foreach(fun(_, Timer) -> loom_clock:cancel(Timer) end, S#state.throttled),
    {noreply, lists:foldl(fun request/2, throttled(#{}, S), maps:keys(S#state.throttled))};
handle_info({capacity_granted, Ref, Id}, S) ->
    case maps:get(Id, S#state.pending, undefined) of
        #{ref := Ref} = Entry -> {noreply, dispatch(Id, Entry, S)};
        _ -> capacity(S, release, [Ref]), {noreply, S}
    end;
handle_info({capacity_denied, Ref, Id, _}, S) ->
    case maps:get(Id, S#state.pending, undefined) of
        #{ref := Ref} = E ->
            settle(E, denied, #{}, operation_denied, S),
            {noreply, S#state{pending = maps:remove(Id, S#state.pending)}};
        _ -> {noreply, S}
    end;
handle_info({worker_completed, Pid, Result}, S) -> {noreply, completed(Pid, Result, S)};
handle_info({'DOWN', _, process, Pid, Reason}, S) -> {noreply, completed(Pid, {error, Reason}, S)};
handle_info({step_timeout, Pid}, S) -> {noreply, timed_out(Pid, S)};
handle_info(_, S) -> {noreply, S}.
request(Id, S) ->
    Busy = maps:is_key(Id, S#state.pending) orelse maps:is_key(Id, S#state.throttled) orelse lists:any(fun(E) -> maps:get(task_id, E) =:= Id end, maps:values(S#state.workers)),
    case active(S) andalso not Busy of
        false -> S;
        true ->
            Pid = loom_project_coordinator:get_task_pid(S#state.coordinator, Id),
            T = loom_task:get_task(Pid),
            case T#task.status of
                ready ->
                    case loop_admission(T, S) of
                        {loop_satisfied, Output} -> gen_statem:call(Pid, {loop_satisfied, Output}), S;
                        {cache_hit, Output, Source} -> gen_statem:call(Pid, {cache_hit, Output, Source}), S;
                        {ok, EId} ->
                            Entry = #{execution_id => EId, task_id => Id, task_pid => Pid},
                            case claim_slot(T, S) of
                                {granted, Ref} -> dispatch(Id, Entry#{ref => Ref}, S);
                                {queued, Ref} -> S#state{pending = (S#state.pending)#{Id => Entry#{ref => Ref}}};
                                {denied, _} -> settle(Entry, denied, #{}, operation_denied, S), S
                            end;
                        {repair_blocked, Decision} -> gen_statem:call(Pid, {repair_decision, Decision, null}), S;
                        {repair_satisfied, Decision, Output} -> gen_statem:call(Pid, {repair_decision, Decision, Output}), S;
                        {limit, Reason} -> gen_statem:call(Pid, {operation_limit_reached, Reason}), S;
                        %% Its rate limits have no room yet: ask again once they refill.
                        {rate_limited, At} ->
                            throttled((S#state.throttled)#{Id => loom_clock:send_at(At, self(), {rate_retry, Id})}, S);
                        %% No room: the queue says when to ask again.
                        {no_room, P} ->
                            ok = loom_admission_queue:wait(S#state.options, P, T, registration(T, S)),
                            throttled((S#state.throttled)#{Id => room}, S);
                        {denied, EId} ->
                            settle(#{execution_id => EId, task_pid => Pid}, denied, #{}, operation_denied, S), S;
                        inactive -> S
                    end;
                _ -> S
            end
    end.
loop_admission(T, S) ->
    {ok, P} = loom_store:get(store(S), projects, T#task.project_id),
    case loom_loop:skip(P, T, store(S)) of
        {skip, Output} -> {loop_satisfied, Output};
        execute ->
            case cached(P, T, S) of
                {hit, Output, Source} -> {cache_hit, Output, Source};
                miss -> admission(T, S)
            end
    end.
%% A step declaring `cache` whose input an earlier run of the same operation
%% completed within the TTL takes that output instead of an attempt. Only a step
%% with no attempt yet: a retry or a resumed pause runs as usual.
cached(P, T, S) ->
    Step = loom_workflow:step(P, T#task.id),
    case {loom_step_cache:step_policy(Step), loom_step_cache:cacheable(maps:get(effect, registration(T, S), undefined))} of
        {none, _} -> miss;
        {_, false} -> miss;
        {Policy, true} ->
            Store = store(S),
            case [E || E = #execution{task_id = Id} <- loom_store:workflow_records(Store, executions, T#task.project_id), Id =:= T#task.id] of
                [] ->
                    W = loom_workflow:metadata(P),
                    loom_step_cache:lookup(Store, maps:get(scope, maps:get(context, W)),
                        loom_step_cache:step_namespace(Step, Policy), loom_step_cache:step_digest(Policy, step_input(P, Step, S)));
                _ -> miss
            end
    end.
%% The input an attempt's envelope carries: run input, step input and the
%% outputs of its dependencies.
step_input(P, Step, S) ->
    W = loom_workflow:metadata(P), Ids = maps:get(task_ids, W),
    #{<<"workflow">> => maps:get(input, maps:get(submission, W)), <<"step">> => maps:get(input, Step),
        <<"dependencies">> => maps:from_list([{D, loom_workflow:output(Dep)} || D <- maps:get(dependencies, Step),
            {ok, Dep} <- [loom_store:get(store(S), tasks, maps:get(D, Ids))]])}.
enqueue(T, S) ->
    {ok, P} = loom_store:get(store(S), projects, T#task.project_id),
    case loom_progress_guard:prepare(P, T, S#state.options) of
        {ok, Plan} ->
            Result = enqueue(T, Plan, S),
            %% A probe given back wakes the steps waiting for the breaker.
            loom_circuit_breaker:flush(),
            Result;
        {error, Decision} -> {repair_blocked, Decision}
    end.
enqueue(T, Plan, S) ->
    loom_store:transaction(store(S), fun() ->
        case loom_store:get(store(S), projects, T#task.project_id) of
            {ok, P = #project{status = active}} ->
                %% A breakpoint on this step pauses the run before it starts.
                case loom_breakpoint:at_step(P, T, S#state.options) of
                    paused -> inactive;
                    none -> enqueue_open(P, T, Plan, S)
                end;
            _ -> inactive
        end
    end).
enqueue_open(P, T, Plan, S) ->
    case loom_continuation:admission(P, T, store(S)) of
        {error, Reason} -> {limit, Reason};
        {ok, Number} ->
            case loom_progress_guard:admit(P, T, store(S), Plan) of
                {ok, Repair} ->
                    %% Room comes first: a step that waits for it takes no
                    %% rate-limit units and no probe of a circuit breaker.
                    case loom_admission_queue:room(S#state.options, P, registration(T, S), S#state.asked =:= T#task.id, store(S)) of
                        ok -> enqueue_room(P, cleared(P, T, capacity_waits), T, Number, Repair, S);
                        {wait, Reason} -> no_room(P, T, Reason, S)
                    end;
                Other -> Other
            end
    end.
enqueue_room(Original, P, T, Number, Repair, S) ->
    %% An open circuit breaker holds the step before it
    %% takes any rate-limit units.
    case loom_circuit_breaker:admit(S#state.options, P, T, store(S)) of
        ok ->
            Closed = cleared(P, T, circuit_waits),
            case loom_rate_limit:admit(S#state.options, Closed, T, store(S)) of
                ok -> enqueue_admitted(cleared(Closed, T, rate_waits), T, Number, Repair, S);
                {wait, At, Names} ->
                    loom_circuit_breaker:release(S#state.options, P, T, store(S)),
                    held(Original, Closed, T, At, Names, rate_waits, S);
                {error, _} -> {limit, rate_limiter_not_configured}
            end;
        {wait, At, Names} -> held(Original, P, T, At, Names, circuit_waits, S);
        {fail, _} -> {limit, circuit_open};
        {error, _} -> {limit, circuit_breaker_not_configured}
    end.
%% One event when a step begins to wait, not one each time it asks.
no_room(P, T, Reason, S) ->
    W = loom_workflow:metadata(P), Waits = maps:get(capacity_waits, W, #{}),
    case maps:is_key(T#task.id, Waits) of
        true -> {no_room, P};
        false ->
            Wait = #{since_unix_ms => loom_clock:now_ms(), reason => Reason},
            Next = P#project{planning_context = #{workflow => W#{capacity_waits => Waits#{T#task.id => Wait}}}},
            loom_workflow:save(Next, maps:get(statuses, W), S#state.options, operation_waiting_for_capacity,
                #{<<"task_id">> => T#task.id, <<"reason">> => atom_to_binary(Reason)}),
            {no_room, Next}
    end.
enqueue_admitted(P, T, Number, Repair, S) ->
    EId = loom_store:next_id(store(S), "execution"),
    Now = loom_clock:now_ms(),
    Registration=registration(T,S),
    Admission = loom_remote:admit(S#state.options,Registration,P,
        loom_operation_capacity:admit(store(S), loom_outstanding_control:limit(S#state.options))),
    {Granted, Budget} = case maps:get(reserved, Admission) of
        false -> {false, #{}};
        true -> loom_budget:admit(store(S), P, T, S#state.options)
    end,
    Capacity = case maps:get(reserved, Admission) andalso not Granted of
        true -> Admission#{reserved => false, reason => budget_denied}; false -> Admission
    end,
    E = #execution{id = EId, project_id = T#task.project_id, task_id = T#task.id,
        attempt = Number, status = queued, queued_at = Now, heartbeat_at = Now, result = loom_remote:placement(store(S), P, T, Registration, priority(T, loom_remote:mark(Registration,maps:merge(maps:merge(Budget#{capacity => Capacity}, Repair), loom_continuation:retry_admission(P, T)))))},
    W = loom_workflow:metadata(P),
    Event = case {Granted, maps:is_key(budget, Budget)} of
        {true, _} -> operation_queued;
        {false, true} -> operation_budget_denied;
        _ -> operation_capacity_denied
    end,
    {AdmissionP, AdmissionE} = case Granted of
        true -> {P, E};
        false ->
            loom_circuit_breaker:release(S#state.options, P, T, store(S)),
            loom_admission_hold:record(P, E)
    end,
    loom_workflow:save(AdmissionP, maps:get(statuses, W), S#state.options, Event,
        #{<<"task_id">> => T#task.id, <<"attempt_id">> => EId}, [{executions, AdmissionE}]),
    case Granted of true -> {ok, EId}; false -> {denied, EId} end.
%% The first time a step waits for its rate limits (`rate_waits`) or an open
%% circuit breaker (`circuit_waits`), the run records since when and for which
%% (one event, not one per retry).
held(Original, P, T, At, Names, Field, S) ->
    W = loom_workflow:metadata(P),
    Waits = maps:get(Field, W, #{}),
    {Event, Named} = case Field of
        rate_waits -> {operation_rate_limited, limiters};
        circuit_waits -> {operation_circuit_open, circuit_breakers}
    end,
    case maps:is_key(T#task.id, Waits) andalso P =:= Original of
        true -> ok;
        false ->
            Wait = maps:get(T#task.id, Waits, #{since_unix_ms => loom_clock:now_ms(), Named => Names}),
            Next = P#project{planning_context = #{workflow => W#{Field => Waits#{T#task.id => Wait}}}},
            loom_workflow:save(Next, maps:get(statuses, W), S#state.options, Event,
                #{<<"task_id">> => T#task.id, atom_to_binary(Named) => Names})
    end,
    {rate_limited, At}.
%% Replace the throttled steps, joining or leaving the rate-wait group as the
%% scheduler starts or stops having any.
throttled(Next, S = #state{throttled = Before, options = O}) ->
    case {map_size(Before), map_size(Next)} of
        {0, N} when N > 0 -> loom_rate_limit:waiting(maps:get(instance_id, O), true);
        {B, 0} when B > 0 -> loom_rate_limit:waiting(maps:get(instance_id, O), false);
        _ -> ok
    end,
    S#state{throttled = Next}.
cleared(P, T, Field) ->
    W = loom_workflow:metadata(P),
    case maps:get(Field, W, #{}) of
        #{} = Waits when is_map_key(T#task.id, Waits) ->
            Rest = maps:remove(T#task.id, Waits),
            P#project{planning_context = #{workflow => case map_size(Rest) of
                0 -> maps:remove(Field, W);
                _ -> W#{Field => Rest}
            end}};
        _ -> P
    end.
%% Remote claims order by the run's submission priority; normal is implied.
priority(#task{priority = normal}, Result) -> Result;
priority(#task{priority = Priority}, Result) -> Result#{priority => Priority}.
dispatch(Id, Entry, S) ->
    Next = S#state{pending = maps:remove(Id, S#state.pending)},
    Pid = maps:get(task_pid, Entry), T = loom_task:get_task(Pid),
    %% Read once: between two reads a pause could end the attempt it must keep.
    case {activity(S), T#task.status} of
        %% A paused run keeps its admitted attempt for when it is unpaused
        %% (admission/2 reuses it); only the worker slot is given back.
        {paused, ready} -> capacity(S, release, [maps:get(ref, Entry)]), Next;
        {active, ready} -> dispatch_active(T, Entry, Next, S);
        _ -> capacity(S, release, [maps:get(ref, Entry)]), finish(Entry, cancelled, #{}, S), Next
    end.
dispatch_active(T, Entry, Next, S) ->
    Pid = maps:get(task_pid, Entry),
    case envelope(T, maps:get(execution_id, Entry), S) of
        {error, _} ->
            settle(Entry, failed, #{}, operation_denied, S),
            capacity(S, release, [maps:get(ref, Entry)]), Next;
        {ok, Envelope} ->
            %% Persist the exact effect intent BEFORE invoking external code.
            %% A restart suspends this attempt; it never blindly dispatches it again.
            {ok, Intent} = loom_store:get(store(S), executions, maps:get(execution_id, Entry)),
            #{module := Module} = Registration = maps:get({maps:get(operation, Envelope), maps:get(operation_version, Envelope)},
                loom_operations:all(S#state.options)),
            _ = code:ensure_loaded(Module),
            ok = loom_task:with_execution(Pid, start_running, Intent#execution{status = running,
                started_at = loom_clock:now_ms(), result = (loom_remote:initialize(Registration, Intent#execution.result))#{intent => Envelope,
                    adapter => #{module => Module, protocol_version => 1, dispatch => maps:get(dispatch, Registration, execute),
                        inspection_supported => maps:get(dispatch, Registration, execute) =:= remote orelse erlang:function_exported(Module, inspect, 2)
                            orelse maps:get(effect, Registration) =:= read_only,
                        cancellation_supported => maps:get(dispatch, Registration, execute) =:= remote orelse erlang:function_exported(Module, cancel, 3)}}}),
            %% The attempt is queued for remote workers now: wake those waiting.
            case maps:get(dispatch, Registration, execute) of
                remote -> loom_remote_wake:notify(maps:get(instance_id, Envelope), maps:get(scope, Envelope));
                _ -> ok
            end,
            Options = #{workflow_options => S#state.options, execution_id => maps:get(execution_id, Entry), completion_owner => self()},
            case loom_worker_sup:start_worker(sibling(S, loom_worker_sup), loom_operation, Envelope, Options) of
                {ok, Worker} ->
                    Monitor = monitor(process, Worker),
                    case {maps:is_key(timeout_ms, loom_workflow:step(S#state.project, T#task.id)),
                            maps:get(dispatch, Registration, execute)} of
                        {true, execute} -> loom_clock:send_at(maps:get(deadline_unix_ms, Envelope), self(), {step_timeout, Worker});
                        _ -> ok
                    end,
                    Next#state{workers = (Next#state.workers)#{Worker => Entry#{monitor => Monitor, effect => maps:get(effect, Envelope), dispatch => maps:get(dispatch, Registration, execute)}}};
                {error, Reason} ->
                    settle(Entry, uncertain, #{}, {fail_running, Reason}, S),
                    capacity(S, release, [maps:get(ref, Entry)]), Next
            end
    end.
completed(Pid, Result, S) ->
    case maps:take(Pid, S#state.workers) of
        error -> S;
        {E, Rest} ->
            demonitor(maps:get(monitor, E), [flush]),
            case faulted(Result, E, S) of
                {ok, #{operation_result := R} = Details} ->
                    Outcome = case maps:get(outcome, R) of completed -> completed; failed -> failed;
                        cancelled -> cancelled; yielded -> yielded; _ -> uncertain end,
                    settle(E, Outcome, Details, {complete_running, Details}, S);
                {error, Reason} -> settle(E, uncertain, #{}, {fail_running, Reason}, S)
            end,
            _ = loom_worker_sup:stop_worker(sibling(S, loom_worker_sup), Pid),
            capacity(S, release, [maps:get(ref, E)]), S#state{workers = Rest}
    end.
%% An injected outcome (loom_fault) replaces what the attempt reported.
faulted({ok, #{operation_result := R} = Details} = Result, Entry, S) ->
    case loom_fault:enabled(S#state.options) of
        false -> Result;
        true ->
            Where = maps:with([workflow_id, task_id, generation], R),
            case [O || O <- [uncertain, failed], loom_fault:hit(S#state.options, outcome, Where#{outcome => O})] of
                [] -> Result;
                [Forced | _] ->
                    _ = Entry,
                    Output = #{<<"reason">> => <<"fault_injected">>},
                    {ok, Details#{operation_result => (maps:without([receipt_ref, usage_microunits], R))#{
                        outcome => Forced, output => case Forced of uncertain -> null; failed -> Output end}}}
            end
    end;
faulted(Result, _, _) -> Result.

%% A local attempt that outlived its step timeout is stopped. An interrupted read
%% fails definitely (step retry policies apply); anything else is a lost worker,
%% recovered or escalated by the operation's journal and recovery policy.
timed_out(Pid, S) ->
    case maps:take(Pid, S#state.workers) of
        error -> S;
        {E, Rest} ->
            demonitor(maps:get(monitor, E), [flush]),
            _ = loom_worker_sup:stop_worker(sibling(S, loom_worker_sup), Pid),
            {ok, #execution{result = #{intent := Intent}}} = loom_store:get(store(S), executions, maps:get(execution_id, E)),
            case maps:get(effect, E) of
                read_only ->
                    Result = (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id,
                        operation_id, generation, input_digest], Intent))#{outcome => failed,
                        output => #{<<"reason">> => <<"step_timeout">>}},
                    Details = #{operation_result => Result},
                    settle(E, failed, Details, {complete_running, Details}, S);
                _ -> settle(E, uncertain, #{}, {fail_running, step_timeout}, S)
            end,
            capacity(S, release, [maps:get(ref, E)]), S#state{workers = Rest}
    end.
cancel_step(Id, S) ->
    Pid = loom_project_coordinator:get_task_pid(S#state.coordinator, Id),
    case loom_task:get_task(Pid) of
        #task{worker_type = Kind, status = waiting_child} when Kind =:= child; Kind =:= map; Kind =:= service -> S;
        _ -> cancel_operation(Id, S)
    end.
cancel_operation(Id, S) ->
    Matches=[E || E<-maps:values(S#state.workers), maps:get(task_id,E)=:=Id, maps:get(dispatch,E,execute)=:=remote],
    Unstarted = lists:any(fun(E) ->
        {ok, Current} = loom_store:get(store(S), executions, maps:get(execution_id,E)),
        loom_remote:unstarted_cancellation(Current) =/= false
    end, Matches),
    case Matches=/=[] andalso not Unstarted andalso maps:get(cancel_grace_ms,maps:get(remote,S#state.options,#{}),0)>0 of
        true -> lists:foreach(fun(E)->loom_remote:request_cancel(S#state.options,maps:get(execution_id,E)) end,Matches), S;
        false -> cancel_immediate(Id,S)
    end.
cancel_immediate(Id, S) ->
    Matches = [{Pid, E} || {Pid, E} <- maps:to_list(S#state.workers), maps:get(task_id, E) =:= Id],
    case Matches of
        [{Pid, E}] ->
            demonitor(maps:get(monitor, E), [flush]),
            loom_remote:request_cancel(S#state.options, maps:get(execution_id, E)),
            _ = loom_worker_sup:stop_worker(sibling(S, loom_worker_sup), Pid),
            {ok, Current} = loom_store:get(store(S), executions, maps:get(execution_id,E)),
            case {loom_remote:unstarted_cancellation(Current), maps:get(effect, E), maps:get(dispatch, E, execute)} of
                {{ok, Proof}, _, remote} ->
                    Details = #{operation_result => Proof, budget_usage => 0,
                        budget_receipt => maps:get(receipt_ref, Proof)},
                    settle(E, cancelled, Details, {complete_running, Details}, S);
                {_, read_only, execute} -> settle(E, cancelled, #{}, cancel, S);
                _ -> settle(E, uncertain, #{}, {fail_running, interrupted_effect}, S)
            end,
            capacity(S, release, [maps:get(ref, E)]), S#state{workers = maps:remove(Pid, S#state.workers)};
        [] ->
            case maps:take(Id, S#state.pending) of
                {E, Rest} ->
                    Ref = maps:get(ref, E),
                    case capacity(S, cancel, [Ref]) of ok -> ok; _ -> capacity(S, release, [Ref]) end,
                    %% No worker has been invoked for a queued attempt, so there
                    %% is no external effect to reconcile regardless of its class.
                    settle(E, cancelled, #{}, cancel, S),
                    S#state{pending = Rest};
                error -> cancel_kept(Id, loom_project_coordinator:get_task_pid(S#state.coordinator, Id), S), S
            end
    end.
%% An attempt admitted but not in memory (kept for the unpause while its run
%% was paused, or found again after a restart) never ran. It ends with its
%% step, in the same commit: left queued it would hold an outstanding-operation
%% slot for good.
cancel_kept(Id, Pid, S) ->
    T = loom_task:get_task(Pid),
    case [E || E = #execution{status = queued} <- loom_store:workflow_records(store(S), executions, T#task.project_id),
            E#execution.task_id =:= Id] of
        [] -> ok = loom_task:cancel(Pid);
        [Last | Older] ->
            Now = loom_clock:now_ms(),
            ok = loom_task:with_execution(Pid, cancel, Last#execution{status = cancelled, finished_at = Now, heartbeat_at = Now}),
            %% A step that had already ended does not commit it: end it alone.
            [finish(#{execution_id => E#execution.id}, cancelled, #{}, S) || E <- [Last | Older],
                {ok, #execution{status = queued}} <- [loom_store:get(store(S), executions, E#execution.id)]],
            ok
    end.
finish(Entry, Status, Result, S) ->
    loom_store:transaction(store(S), fun() ->
        E = finished(Entry, Status, Result, S),
        {ok, P} = loom_store:get(store(S), projects, E#execution.project_id),
        W = loom_workflow:metadata(P),
        loom_workflow:save(P, maps:get(statuses, W), S#state.options, operation_finished,
            #{<<"attempt_id">> => E#execution.id, <<"status">> => atom_to_binary(Status)}, [{executions, E}]), ok
    end).
settle(Entry, Status, Result, Action, S) ->
    loom_task:with_execution(maps:get(task_pid, Entry), Action, finished(Entry, Status, Result, S)).
finished(Entry, Status, Result, S) ->
    {ok, E} = loom_store:get(store(S), executions, maps:get(execution_id, Entry)),
    Now = loom_clock:now_ms(),
    Duration = case E#execution.started_at of undefined -> undefined; Started -> max(0, Now - Started) end,
    E#execution{status = Status, finished_at = Now,
        heartbeat_at = Now, duration_ms = Duration, result = maps:merge(E#execution.result, Result)}.
envelope(T, EId, S) ->
    W = loom_workflow:metadata(S#state.project),
    Enabled = maps:get(tracing, S#state.options, false),
    loom_trace:span(Enabled, maps:get(traceparent, W, undefined), <<"loom.dispatch">>, parent,
        fun() -> case build_envelope(T, EId, S) of
            {ok, Envelope} -> {ok, loom_trace:attach(Envelope, Enabled)};
            Error -> Error
        end end).
build_envelope(T, EId, S) ->
    P = S#state.project, Step = loom_workflow:step(P, T#task.id),
    Input = step_input(P, Step, S),
    case loom_protocol:digest(payload, #{schema_version => 1, value => Input}) of
        {ok, Digest} ->
            {ok, Entry} = loom_operations:find({maps:get(operation, Step), maps:get(operation_version, Step)}, S#state.options),
            {ok, E} = loom_store:get(store(S), executions, EId),
            Budget = maps:merge(loom_budget:envelope(E), loom_loop:envelope(P, T)),
            Envelope0 = loom_workflow:envelope(P, T, EId),
            %% A step timeout caps this attempt's deadline (never past the run's).
            Deadline = case maps:find(timeout_ms, Step) of
                {ok, Timeout} -> min(maps:get(deadline_unix_ms, Envelope0), loom_clock:now_ms() + Timeout);
                error -> maps:get(deadline_unix_ms, Envelope0)
            end,
            Base = maps:merge(Envelope0#{input => Input, input_digest => Digest, deadline_unix_ms => Deadline,
                effect => maps:get(effect, Entry), generation => E#execution.attempt}, Budget),
            case loom_progress_guard:envelope(P, E, Base, S#state.options) of
                {ok, Guarded} -> loom_continuation:retry_envelope(P, E, Guarded, S#state.options);
                Error -> Error
            end;
        _ -> {error, input_limit_exceeded}
    end.
active(S) -> activity(S) =:= active.
%% A paused run (loom_workflow pause) starts no attempt until unpaused. Cancelling it
%% leaves the pause in place, but ends its attempts.
activity(S) ->
    case loom_store:get(store(S), projects, (S#state.project)#project.id) of
        {ok, P = #project{status = active}} ->
            case loom_workflow:metadata(P) of
                #{stop_target := _} -> stopping;
                #{pause := _} -> paused;
                _ -> active
            end;
        _ -> ended
    end.
store(S) -> loom_services:store(S#state.options).
%% Every attempt that ends gives its place back here.
capacity(S, release, Args) ->
    loom_admission_queue:freed(S#state.options),
    case Args of [remote] -> ok; _ -> capacity_call(S, release, Args) end;
capacity(S, Method, Args) -> capacity_call(S, Method, Args).
capacity_call(S, Method, Args) -> loom_services:capacity_call(maps:get(capacity_manager, S#state.options), Method, Args).
sibling(S, Name) -> {Name, Pid, _, _} = lists:keyfind(Name, 1, supervisor:which_children(S#state.project_sup)), Pid.

registration(T,S)->
    Step=loom_workflow:step(S#state.project,T#task.id),
    {ok,Entry}=loom_operations:find({maps:get(operation,Step),maps:get(operation_version,Step)},S#state.options), Entry.
claim_slot(T,S)->case maps:get(dispatch,registration(T,S),execute) of
    remote->{granted,remote};
    _->capacity(S,request,[T#task.project_id,T#task.id,T#task.requested_by,T#task.priority,self()])
end.
%% Recreate watchers, never external execution or a new attempt identity.
attach(S) ->
    case loom_store:get(store(S),projects,(S#state.project)#project.id) of
        {ok,#project{status=active}}->attach_active(S);
        _->S
    end.
attach_active(S) ->
    Es=loom_store:workflow_records(store(S),executions,(S#state.project)#project.id),
    lists:foldl(fun
        (E=#execution{status=running,result=#{intent:=I,remote_worker:=_}},Acc)->
            Pid=loom_project_coordinator:get_task_pid(Acc#state.coordinator,E#execution.task_id),
            case (loom_task:get_task(Pid))#task.status of
                running->
                    Opts=#{workflow_options=>Acc#state.options,execution_id=>E#execution.id,completion_owner=>self()},
                    {ok,Worker}=loom_worker_sup:start_worker(sibling(Acc,loom_worker_sup),loom_operation,I,Opts),
                    Entry=#{task_id=>E#execution.task_id,task_pid=>Pid,execution_id=>E#execution.id,ref=>remote,
                        monitor=>monitor(process,Worker),effect=>maps:get(effect,I),dispatch=>remote},
                    Acc#state{workers=(Acc#state.workers)#{Worker=>Entry}};
                _->Acc
            end;
        (_,Acc)->Acc
    end,S,Es).

%% A step's attempt admitted but never dispatched (kept while its run was
%% paused, or found again after a coordinator restart) is the one it runs, in
%% process or on a remote worker: a second one would leave it queued for good,
%% which keeps the run from ever being cancelled.
admission(T,S) ->
    Existing=[E || E=#execution{status=queued,result=R} <-
        loom_store:workflow_records(store(S),executions,T#task.project_id),E#execution.task_id=:=T#task.id,
        admitted(R)],
    case lists:keysort(#execution.id,Existing) of [E|_]->{ok,E#execution.id}; []->enqueue(T,S) end.
admitted(#{remote_worker:=#{state:=State}}) -> State=:=admitted;
admitted(_) -> true.
