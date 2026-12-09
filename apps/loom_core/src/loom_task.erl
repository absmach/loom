%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Generic step lifecycle. Product validation/review/repair are registered operations.
%% Compact transient transaction/query heaps when idle. Keep process identity,
%% monitors, timers and command wake-up semantics; do not retire persisted runs.
-module(loom_task).
-behaviour(gen_statem).
-include_lib("loom_store/include/loom_store.hrl").
-export([start_link/1, start_link/2, start_link/3, resume_link/3, get_task/1,
    mark_ready_async/1, mark_ready/1, start_running/1, complete_running/2, fail_running/2, cancel/1, with_execution/3]).
-export([init/1, callback_mode/0, handle_event/4, terminate/3]).
start_link(T) -> start_link(T, undefined, #{}).
start_link(T, Owner) -> start_link(T, Owner, #{}).
start_link({resume, T}, Owner, O) -> resume_link(T, Owner, O);
start_link(T, Owner, O) -> gen_statem:start_link(?MODULE, {T#task{status = waiting_dependencies}, Owner, O}, [{hibernate_after, 1000}]).
resume_link(T, Owner, O) -> gen_statem:start_link(?MODULE, {T, Owner, O}, [{hibernate_after, 1000}]).
get_task(P) -> gen_statem:call(P, get_task).
mark_ready_async(P) -> gen_statem:cast(P, mark_ready).
mark_ready(P) -> gen_statem:call(P, mark_ready).
start_running(P) -> gen_statem:call(P, start_running).
complete_running(P, R) -> gen_statem:call(P, {complete_running, R}).
fail_running(P, R) -> gen_statem:call(P, {fail_running, R}).
cancel(P) -> gen_statem:call(P, cancel).
with_execution(P, Action, Execution) -> gen_statem:call(P, {with_execution, Action, Execution}).
callback_mode() -> [handle_event_function, state_enter].
%% A journaled step reattached while it waits (an instance restart) takes what
%% arrived while nothing could wake it: a queued message or a held event.
init({T = #task{status = waiting_signal, worker_type = operation}, Owner, O}) ->
    {ok, waiting_signal, #{task => T, owner => Owner, options => O}, [{next_event, internal, check_arrived}]};
init({T, Owner, O}) -> {ok, T#task.status, #{task => T, owner => Owner, options => O}}.
terminate(_, _, _) -> ok.
handle_event(enter, _, Status, D = #{task := T, options := O, owner := Owner}) ->
    Next = T#task{status = Status}, Store = loom_services:store(O),
    case maps:get(committed, D, false) of
        true -> ok;
        false -> loom_store:transaction(Store, fun() ->
            case {loom_store:get(Store, tasks, Next#task.id), maps:get(execution, D, undefined)} of
                {{ok, Next}, undefined} -> ok;
                _ -> persist(Next, D)
            end
        end),
        loom_circuit_breaker:flush()
    end,
    loom_signal:arm(Next, O),
    loom_retry:arm(Next, O),
    case Owner of undefined -> ok; _ -> Owner ! {task_status, T#task.id, Status} end,
    {keep_state, maps:without([committed, execution, writes], D#{task => Next})};
handle_event({call, From}, {gate_commit, Decision, Project, Statuses, Audit}, waiting_gate, D = #{task := T, options := O}) ->
    Status = case Decision of approve -> completed; reject -> rejected end,
    Next = T#task{status = Status},
    try loom_workflow:save(Project, Statuses, O, workflow_gate_decided, Audit, [{tasks, Next}]) of
        Saved -> {next_state, Status, D#{task => Next, committed => true}, [{reply, From, {ok, Saved}}]}
    catch
        error:stale_revision -> {keep_state, D, [{reply, From, loom_workflow:error_result(stale_revision)}]};
        error:{transaction_aborted, {stale_revision, _}} -> {keep_state, D, [{reply, From, loom_workflow:error_result(stale_revision)}]}
    end;
handle_event({call, From}, {signal_commit, Value, Project, Statuses0, Audit}, waiting_signal,
        D = #{task := T = #task{worker_type = operation}, options := O}) ->
    %% A signal for a yielded operation completes its journaled wait and
    %% resumes the step with a new attempt instead of completing it.
    Store = loom_services:store(O),
    Result = try loom_store:transaction(Store, fun() ->
        %% A message wait takes the run's next queued message instead of `Value`.
        case {loom_clock:now_ms() < loom_signal:yield_deadline(T),
                loom_inbox:resolve_waiting(Store, T, Value, maps:get(<<"signal_name">>, Audit, none))} of
            {true, {ok, Entry, Extra}} ->
                Next = T#task{status = ready, execution_history = T#task.execution_history ++ [#{signal_received => true}]},
                Saved = loom_workflow:save(Project, Statuses0#{T#task.id => ready}, O, workflow_signalled, Audit,
                    [{tasks, Next}, {journal_entries, Entry}] ++ Extra),
                {ok, Saved, Next};
            _ -> loom_workflow:error_result(wait_expired)
        end
    end) catch
        error:stale_revision -> loom_workflow:error_result(stale_revision);
        error:{transaction_aborted, {stale_revision, _}} -> loom_workflow:error_result(stale_revision)
    end,
    case Result of
        {ok, Saved, Next} -> {next_state, ready, D#{task => Next, committed => true}, [{reply, From, {ok, Saved}}]};
        Error -> {keep_state, D, [{reply, From, Error}]}
    end;
handle_event({call, From}, {signal_commit, Value, Project, Statuses, Audit}, waiting_signal,
        D = #{task := T, options := O}) ->
    Store = loom_services:store(O),
    Result = try loom_store:transaction(Store, fun() ->
        case loom_clock:now_ms() < loom_signal:deadline(Project, T#task.id) of
            true ->
                Next = T#task{status = completed, execution_history = T#task.execution_history ++
                    [#{signal_received => true, operation_result => #{outcome => completed, output => Value}}]},
                Saved = loom_workflow:save(Project, Statuses, O, workflow_signalled, Audit, [{tasks, Next}]),
                {ok, Saved, Next};
            false -> loom_workflow:error_result(wait_expired)
        end
    end) catch
        error:stale_revision -> loom_workflow:error_result(stale_revision);
        error:{transaction_aborted, {stale_revision, _}} -> loom_workflow:error_result(stale_revision)
    end,
    case Result of
        {ok, Saved, Next} -> {next_state, completed, D#{task => Next, committed => true}, [{reply, From, {ok, Saved}}]};
        Error -> {keep_state, D, [{reply, From, Error}]}
    end;
%% An operator resolves a waiting step (loom_workflow resolve_step): completed
%% with the given output, or skipped. A yielded journaled step's attempt has
%% ended, so nothing is running; its open wait entry stays as it was.
handle_event({call, From}, {resolve_commit, Outcome, Output, Project, Statuses, Audit}, Status,
        D = #{task := T, options := O})
        when Status =:= waiting_signal; Status =:= sleeping; Status =:= waiting_children ->
    Resolved = #{resolved => #{outcome => Outcome, actor_id => maps:get(<<"actor_id">>, Audit),
        reason => maps:get(<<"reason">>, Audit), at_unix_ms => loom_clock:now_ms()}},
    Entry = case Outcome of
        completed -> Resolved#{operation_result => #{outcome => completed, output => Output}};
        skipped -> Resolved#{skipped => resolved}
    end,
    Next = T#task{status = Outcome, execution_history = T#task.execution_history ++ [Entry]},
    try loom_workflow:save(Project, Statuses, O, workflow_step_resolved, Audit, [{tasks, Next}]) of
        Saved -> {next_state, Outcome, D#{task => Next, committed => true}, [{reply, From, {ok, Saved}}]}
    catch
        error:stale_revision -> {keep_state, D, [{reply, From, loom_workflow:error_result(stale_revision)}]};
        error:{transaction_aborted, {stale_revision, _}} -> {keep_state, D, [{reply, From, loom_workflow:error_result(stale_revision)}]}
    end;
%% A child run named by a wait_any branch finished (loom_children poll): the
%% step resumes with that branch, unless something else won meanwhile.
handle_event({call, From}, any_child_ready, waiting_signal, D = #{task := T, options := O}) ->
    Store = loom_services:store(O),
    case loom_journal:waiting_entry(Store, T) of
        #journal_entry{data = #{any := Branches}} ->
            case loom_journal:any_child_finished(Store, Branches) of
                {Name, Value} ->
                    {ok, Entry} = loom_journal:resolve_waiting(Store, T,
                        #{<<"name">> => Name, <<"value">> => Value}, #{wait_outcome => signalled}),
                    transition({call, From}, ready, D#{writes => [{journal_entries, Entry}],
                        task => T#task{execution_history = T#task.execution_history ++ [#{signal_received => true}]}});
                none -> {keep_state, D, [{reply, From, ok}]}
            end;
        _ -> {keep_state, D, [{reply, From, ok}]}
    end;
handle_event({call, From}, any_child_ready, _, D) -> {keep_state, D, [{reply, From, ok}]};
handle_event(internal, check_arrived, waiting_signal, D) ->
    %% Still waiting: no state change, so no enter event clears the commit mark.
    case wait_or_resume(internal, D) of
        {next_state, waiting_signal, Next} -> {keep_state, maps:remove(committed, Next)};
        Resumed -> Resumed
    end;
%% An operator moves the step's timer (loom_workflow reschedule_timer): the
%% run's wait deadline for a sleep or wait step, or a yielded journaled step's
%% waiting entry. The old timer may still fire; due/2 re-arms it until the new time.
handle_event({call, From}, {reschedule_commit, Deadline, Project, Statuses, Audit}, Status,
        D = #{task := T, options := O}) when Status =:= sleeping; Status =:= waiting_signal ->
    Store = loom_services:store(O),
    Previous = loom_signal:current_deadline(T, O),
    {Saving, Writes} = case T#task.worker_type of
        operation ->
            case loom_journal:waiting_entry(Store, T) of
                #journal_entry{data = E} = J -> {Project, [{journal_entries, J#journal_entry{data = E#{deadline_unix_ms => Deadline}}}]};
                none -> {Project, []}
            end;
        _ ->
            W = loom_workflow:metadata(Project),
            {Project#project{planning_context = #{workflow => W#{wait_deadlines =>
                (maps:get(wait_deadlines, W, #{}))#{T#task.id => Deadline}}}}, []}
    end,
    Entry = #{rescheduled => #{deadline_unix_ms => Deadline, previous_unix_ms => Previous,
        actor_id => maps:get(<<"actor_id">>, Audit), reason => maps:get(<<"reason">>, Audit),
        at_unix_ms => loom_clock:now_ms()}},
    Next = T#task{execution_history = T#task.execution_history ++ [Entry]},
    try loom_workflow:save(Saving, Statuses, O, workflow_timer_rescheduled,
            Audit#{<<"previous_unix_ms">> => Previous}, [{tasks, Next} | Writes]) of
        Saved ->
            loom_clock:send_at(Deadline, self(), timer_message(Status)),
            {keep_state, D#{task => Next}, [{reply, From, {ok, Saved}}]}
    catch
        error:stale_revision -> {keep_state, D, [{reply, From, loom_workflow:error_result(stale_revision)}]};
        error:{transaction_aborted, {stale_revision, _}} -> {keep_state, D, [{reply, From, loom_workflow:error_result(stale_revision)}]}
    end;
handle_event({call, From}, {reschedule_commit, _, _, _, _}, _, D) ->
    {keep_state, D, [{reply, From, loom_workflow:error_result(step_not_waiting)}]};
handle_event(info, Timer, Status, D = #{task := T, options := O})
        when (Timer =:= sleep_due andalso Status =:= sleeping) orelse (Timer =:= signal_timeout andalso Status =:= waiting_signal) ->
    %% A timer an operator moved later fires at its old time: wait for the new one.
    case loom_signal:current_deadline(T, O) of
        Due when Due > 0 ->
            case loom_clock:now_ms() < Due of
                true -> loom_clock:send_at(Due, self(), Timer), {keep_state, D};
                false -> due(Timer, Status, D)
            end;
        _ -> due(Timer, Status, D)
    end;
handle_event({call, From}, {resolve_commit, _, _, _, _, _}, _, D) ->
    {keep_state, D, [{reply, From, loom_workflow:error_result(step_not_resolvable)}]};
handle_event({call, From}, {join_ready, Results}, waiting_children, D = #{task := T, options := O}) ->
    case loom_journal:resolve_waiting(loom_services:store(O), T, Results, #{}) of
        {ok, Entry} ->
            transition({call, From}, ready, D#{writes => [{journal_entries, Entry}],
                task => T#task{execution_history = T#task.execution_history ++ [#{join_completed => true}]}});
        none -> {keep_state, D, [{reply, From, {error, join_not_waiting}}]}
    end;
handle_event(Type, {skip, Condition}, waiting_dependencies, D = #{task := T}) ->
    transition(Type, skipped, D#{task => T#task{execution_history = T#task.execution_history ++ [#{skipped => Condition}]}});
handle_event({call, From}, {child_join, Status, Output}, waiting_child, D = #{task := T}) ->
    Result = #{child_join => true, operation_result => #{outcome => Status, output => Output}},
    transition({call, From}, Status, D#{task => T#task{execution_history = T#task.execution_history ++ [Result]}});
handle_event(Type, {with_execution, Action, Execution}, Status, D) ->
    handle_event(Type, Action, Status, D#{execution => Execution});
handle_event({call, From}, get_task, _, D) -> {keep_state, D, [{reply, From, maps:get(task, D)}]};
handle_event(Type, mark_ready, waiting_dependencies, D = #{task := T}) ->
    transition(Type, case T#task.worker_type of gate -> waiting_gate; wait -> waiting_signal; sleep -> sleeping;
        child -> waiting_child; map -> waiting_child; service -> waiting_child; _ -> ready end, D);
handle_event(Type, start_running, ready, D) -> transition(Type, running, D);
handle_event(Type, {complete_running, #{operation_result := R} = Result}, running, D = #{task := T}) ->
    Status0 = case maps:get(outcome, R) of completed -> completed; failed -> failed; cancelled -> cancelled;
        yielded -> yielded; _ -> uncertain end,
    {Status1, LoopDecision} = loom_loop:status(Status0, D, R),
    Recorded0 = case LoopDecision of not_applicable -> Result; _ -> Result#{loop_decision => LoopDecision} end,
    {Status2, Recorded1, Next} = automatic_retry(Status1, LoopDecision, R, Recorded0, D),
    {Status, Recorded} = pause(Status2, Recorded1, D),
    Paused = Next#{task => T#task{execution_history = T#task.execution_history ++ [Recorded]}},
    case Status of
        waiting_signal -> wait_or_resume(Type, Paused);
        _ -> transition(Type, Status, Paused)
    end;
handle_event(info, retry_due, retry_waiting, D) ->
    transition(cast, ready, D);
handle_event(Type, {fail_running, Reason}, running, D = #{task := T}) ->
    {Status, Recorded, Next} = case worker_lost(D) of
        {retry, Lost} -> {retry_waiting, #{worker_lost => true, automatic_retry => recovery(Lost)}, Lost};
        final -> escalate(uncertain, {failed, Reason}, D)
    end,
    transition(Type, Status, Next#{task => T#task{execution_history = T#task.execution_history ++ [Recorded]}});
handle_event(Type, {gate_decision, Decision}, waiting_gate, D) when Decision =:= approve; Decision =:= reject ->
    transition(Type, case Decision of approve -> completed; reject -> rejected end, D);
handle_event(Type, {operation_limit_reached, Reason}, _, D = #{task := T}) ->
    Result = #{operation_result => #{outcome => failed, output => #{<<"reason">> => atom_to_binary(Reason)}}},
    transition(Type, failed, D#{task => T#task{execution_history = T#task.execution_history ++ [Result]}});
handle_event(Type, {cache_hit, Output, Source}, ready, D = #{task := T}) ->
    Result = #{cache_hit => Source, operation_result => #{outcome => completed, output => Output}},
    transition(Type, completed, D#{task => T#task{execution_history = T#task.execution_history ++ [Result]}});
handle_event(Type, {loop_satisfied, Output}, ready, D = #{task := T}) ->
    Result = #{loop_satisfied => true, operation_result => #{outcome => completed, output => Output}},
    transition(Type, completed, D#{task => T#task{execution_history = T#task.execution_history ++ [Result]}});
handle_event(Type, {repair_decision, Decision, Output}, ready, D = #{task := T}) ->
    Status = case maps:get(status, Decision) of satisfied -> completed; blocked -> failed end,
    Value = case Status of completed -> Output; failed -> #{<<"reason">> => atom_to_binary(maps:get(reason, Decision))} end,
    Result = #{repair_decision => Decision, operation_result => #{outcome => Status, output => Value}},
    transition(Type, Status, D#{task => T#task{execution_history = T#task.execution_history ++ [Result]}});
handle_event(Type, operation_denied, _, D) -> transition(Type, failed, D);
handle_event(Type, cancel, Status, D) ->
    case loom_workflow:terminal(Status) of true -> reply(Type, D); false -> transition(Type, cancelled, D) end;
handle_event({call, From}, _, _, D) -> {keep_state, D, [{reply, From, {error, stale_task_state}}]};
handle_event(_, _, _, D) -> {keep_state, D}.
transition({call, From}, Status, D = #{task := T, options := O}) ->
    %% gen_statem emits reply actions before invoking the state-enter callback.
    %% Commit here so the scheduler cannot dispatch or settle against stale intent.
    Next = T#task{status = Status},
    loom_store:transaction(loom_services:store(O), fun() -> persist(Next, D) end),
    loom_circuit_breaker:flush(),
    {next_state, Status, D#{task => Next, committed => true}, [{reply, From, ok}]};
transition(cast, Status, D) -> {next_state, Status, D}.
reply({call, From}, D) -> {keep_state, D, [{reply, From, ok}]};
reply(_, D) -> {keep_state, D}.

%% A definite failure may become a delayed new attempt. The decision and its
%% not-before instant commit with the failed attempt; the attempt itself stays
%% `failed` and is marked as replaced so continuation treats it as settled.
%% An embedded exception or a remote worker that never reported is a lost
%% worker: a journaled step with only safe open entries is replaced at once.
automatic_retry(Status, not_applicable, #{output := #{<<"reason">> := <<"executor_failed">>}} = R, Recorded, D)
        when Status =:= failed; Status =:= uncertain ->
    case worker_lost(D) of
        {retry, Next} -> {retry_waiting, Recorded#{worker_lost => true, automatic_retry => recovery(Next)}, Next};
        final when Status =:= uncertain -> escalate(uncertain, Recorded, D);
        final -> automatic_retry(Status, plain, R, Recorded, D)
    end;
%% A reconcile check could not settle an uncertain effect.
automatic_retry(uncertain, not_applicable, #{output := #{<<"reason">> := <<"unresolved_effect">>}}, Recorded, D) ->
    escalate(uncertain, Recorded, D);
automatic_retry(uncertain, not_applicable, _, Recorded, D = #{execution := #execution{result = #{remote_worker := RW}}})
        when not is_map_key(reported_result, RW) ->
    case worker_lost(D) of
        {retry, Next} -> {retry_waiting, Recorded#{worker_lost => true, automatic_retry => recovery(Next)}, Next};
        final -> escalate(uncertain, Recorded, D)
    end;
%% Its report arrived after its lease lapsed, and before that was noticed here: the
%% worker was lost all the same. Where no new attempt may take over, the step stays
%% uncertain and the report is there to reconcile it with.
automatic_retry(uncertain, not_applicable, _, Recorded, D = #{execution := #execution{result =
        #{remote_worker := #{completion_reply := #{requires_reconciliation := true}}}}}) ->
    case worker_lost(D) of
        {retry, Next} -> {retry_waiting, Recorded#{worker_lost => true, automatic_retry => recovery(Next)}, Next};
        final -> {uncertain, Recorded, D}
    end;
automatic_retry(failed, Loop, R, Recorded, D = #{task := T, options := O, execution := E})
        when Loop =:= not_applicable; Loop =:= plain ->
    case loom_store:get(loom_services:store(O), projects, T#task.project_id) of
        {ok, P = #project{planning_context = #{workflow := _}}} ->
            case loom_retry:decide(P, T, E, R, O) of
                {retry, Info} ->
                    Marked = E#execution{result = (E#execution.result)#{automatic_retry => Info}},
                    {retry_waiting, Recorded#{automatic_retry => Info}, D#{execution => Marked}};
                final -> {failed, Recorded, D}
            end;
        _ -> {failed, Recorded, D}
    end;
automatic_retry(Status, _, _, Recorded, D) -> {Status, Recorded, D}.

recovery(#{execution := #execution{result = #{automatic_retry := Info}}}) -> Info.

%% Recovery policy `on_unresolved: fail` (and `surface`, the default, when the
%% uncertainty did not reach the code): an effect nothing could settle fails the
%% step instead of suspending the run, so autonomous workflows never wait for a
%% person. The open journal entry stays recorded as open.
escalate(uncertain, Recorded, D = #{options := O, execution := #execution{result = #{intent := I}}}) ->
    Policy = loom_journal:recovery(O, I),
    %% `surface` fails what could not reach the code, unless the registration asks
    %% to suspend an effect class (`billable: :suspend`, `uncertain: :suspend`).
    Fail = case maps:get(on_unresolved, Policy) of
        fail -> true;
        surface -> not lists:member(suspend, [maps:get(billable, Policy), maps:get(uncertain, Policy)]);
        suspend -> false
    end,
    case loom_journal:journaled(O, I) andalso Fail of
        true when is_map(Recorded) -> {failed, Recorded#{unresolved_effect => escalated}, D};
        true -> {failed, Recorded, D};
        false -> {uncertain, Recorded, D}
    end;
escalate(Status, Recorded, D) -> {Status, Recorded, D}.

%% A yielded attempt pauses the step on its pending journal entry. Yielding
%% without a recorded sleep or wait is a protocol error and fails the step.
pause(yielded, Recorded, #{task := T, options := O}) ->
    case loom_journal:waiting_entry(loom_services:store(O), T) of
        #journal_entry{data = #{kind := Kind} = E} ->
            Yield = maps:with([key, kind, deadline_unix_ms, signal_name], E),
            {case Kind of sleep -> sleeping; rate_limit -> sleeping; circuit -> sleeping; retry -> sleeping; wait -> waiting_signal; join -> waiting_children end,
                Recorded#{yielded => Yield}};
        none -> {failed, Recorded#{yielded => none}}
    end;
pause(Status, Recorded, _) -> {Status, Recorded}.

%% A step pausing on a wait: in the same commit as the pause, take what arrived
%% while its attempt was ending (a queued message, a held event, a queued
%% request) and resume at once, or wait. What arrives after this commit finds
%% the step waiting.
wait_or_resume(Type, D = #{task := T, options := O}) ->
    Store = loom_services:store(O),
    {Status, Done} = loom_store:transaction(Store, fun() ->
        case arrived(Store, T) of
            {ok, Entry, Extra} ->
                Resumed = T#task{status = ready,
                    execution_history = T#task.execution_history ++ [#{signal_received => true}]},
                persist(Resumed, D#{writes => maps:get(writes, D, []) ++ [{journal_entries, Entry}] ++ Extra}),
                {ready, Resumed};
            none ->
                Waiting = T#task{status = waiting_signal},
                persist(Waiting, D),
                {waiting_signal, Waiting}
        end
    end),
    loom_circuit_breaker:flush(),
    Next = maps:without([writes], D#{task => Done, committed => true}),
    case Type of
        {call, From} -> {next_state, Status, Next, [{reply, From, ok}]};
        _ -> {next_state, Status, Next}
    end.

arrived(Store, T) ->
    Inbox = loom_inbox:signal_name(), Unpause = loom_journal:pause_signal(),
    case loom_journal:waiting_entry(Store, T) of
        #journal_entry{data = #{signal_name := Inbox}} -> loom_inbox:resolve_waiting(Store, T, null);
        %% A wait_any: a message queued, or an event held, while the attempt ended.
        #journal_entry{data = #{any := Branches, key := Key}} ->
            Finished = loom_journal:any_child_finished(Store, Branches),
            Message = [B || B = #{kind := message} <- Branches],
            Queued = case {Finished, Message} of
                %% A child that finished while the attempt was ending.
                {{Child, Value}, _} ->
                    {ok, Done} = loom_journal:resolve_waiting(Store, T,
                        #{<<"name">> => Child, <<"value">> => Value}, #{wait_outcome => signalled}),
                    {ok, Done, []};
                {none, []} -> none;
                {none, _} -> loom_inbox:resolve_waiting(Store, T, null, Inbox)
            end,
            case Queued of
                none ->
                    Held = [{Name, Event} || #{kind := event, name := Name, event_type := Type} <- Branches,
                        {ok, Event} <- [loom_event_wait:held_event(Store, T, Key, Type)]],
                    case Held of
                        [] -> none;
                        [{Name, Event} | _] ->
                            {ok, Entry} = loom_journal:resolve_waiting(Store, T,
                                #{<<"name">> => Name, <<"value">> => Event}, #{wait_outcome => signalled}),
                            {ok, Entry, []}
                    end;
                Found -> Found
            end;
        %% The run was unpaused (or paused again by another command) while this
        %% attempt was ending at a paused call: resume now.
        #journal_entry{data = #{signal_name := Unpause, key := Key}} ->
            {ok, P} = loom_store:get(Store, projects, T#task.project_id),
            Still = case loom_workflow:metadata(P) of
                #{pause := #{command_id := Command}} ->
                    Suffix = <<"#pause:", Command/binary>>,
                    byte_size(Key) >= byte_size(Suffix) andalso
                        binary:part(Key, byte_size(Key) - byte_size(Suffix), byte_size(Suffix)) =:= Suffix;
                _ -> false
            end,
            case Still of
                true -> none;
                false ->
                    case loom_journal:resolve_waiting(Store, T, null, #{wait_outcome => signalled}) of
                        {ok, Entry} -> {ok, Entry, []};
                        none -> none
                    end
            end;
        #journal_entry{data = #{signal_name := <<"event:", _/binary>>} = E} ->
            case loom_event_wait:take_held(Store, T, E) of
                {ok, Entry} -> {ok, Entry, []};
                none -> none
            end;
        %% A request queued while the step was busy (loom_request).
        #journal_entry{data = #{kind := wait}} = Wait -> loom_request:take_queued(Store, T, Wait);
        _ -> none
    end.

%% Complete the pending sleep or wait and resume the step with a new attempt.
resume(Outcome, Extra, Mark, D = #{task := T, options := O}) ->
    case loom_journal:resolve_waiting(loom_services:store(O), T, Outcome, Extra) of
        {ok, Entry} ->
            transition(cast, ready, D#{writes => [{journal_entries, Entry}],
                task => T#task{execution_history = T#task.execution_history ++ [#{Mark => true}]}});
        none -> transition(cast, failed, D)
    end.

%% Worker loss on a journaled step with only safe open entries becomes an
%% immediate replacement attempt; anything else stays as reported.
worker_lost(D = #{task := T, options := O, execution := E}) ->
    case loom_store:get(loom_services:store(O), projects, T#task.project_id) of
        {ok, P = #project{planning_context = #{workflow := _}}} ->
            case loom_retry:recover_lost(P, T, E, O) of
                {retry, Info} ->
                    {retry, D#{execution => E#execution{status = failed,
                        result = (E#execution.result)#{automatic_retry => Info}}}};
                final -> final
            end;
        _ -> final
    end;
worker_lost(_) -> final.

%% The step, attempt (including its intent/result), projection and event cross
%% the durability boundary together. A worker is started only after this returns.
%% A completed attempt of a step declaring `cache` stores its output for later
%% runs (loom_step_cache), in the commit that records the completion.
cache_result(Store, P, T = #task{status = completed, worker_type = operation},
        #execution{status = completed, result = #{intent := #{input := Input}}}) ->
    Step = loom_workflow:step(P, T#task.id),
    case loom_step_cache:step_policy(Step) of
        none -> ok;
        Policy ->
            W = loom_workflow:metadata(P),
            loom_step_cache:store(Store, maps:get(scope, maps:get(context, W)),
                loom_step_cache:step_namespace(Step, Policy), loom_step_cache:step_digest(Policy, Input),
                loom_workflow:output(T), maps:get(ttl_ms, Policy),
                #{workflow_id => P#project.id, task_id => T#task.id, step_id => maps:get(id, Step)})
    end;
cache_result(_, _, _, _) -> ok.

persist(T, #{options := O} = D) ->
    Store = loom_services:store(O),
    Writes = [{tasks, T}] ++ case maps:get(execution, D, undefined) of
        undefined -> []; E -> [{executions, loom_remote:merge(E, Store)}]
    end ++ maps:get(writes, D, []),
    case loom_store:get(Store, projects, T#task.project_id) of
        {ok, P = #project{planning_context = #{workflow := W}}} ->
            Held = [case Write of {executions, X} -> {executions, loom_remote:hold(P, X)}; _ -> Write end || Write <- Writes],
            cache_result(Store, P, T, maps:get(execution, D, undefined)),
            case maps:get(execution, D, undefined) of
                undefined -> ok;
                Outcome -> loom_circuit_breaker:observe(O, Store, P, T, Outcome)
            end,
            Statuses = (maps:get(statuses, W))#{T#task.id => T#task.status},
            {Event, Audit} = case lists:reverse(T#task.execution_history) of
                [#{skipped := Condition} | _] when T#task.status =:= skipped ->
                    {step_skipped, #{<<"condition_step">> => maps:get(step, Condition)}};
                [#{automatic_retry := Info} | _] when T#task.status =:= retry_waiting ->
                    {operation_retry_scheduled, #{<<"reason">> => atom_to_binary(maps:get(reason, Info, failure)),
                        <<"attempt">> => maps:get(attempt, Info),
                        <<"next_attempt">> => maps:get(next_attempt, Info),
                        <<"not_before_unix_ms">> => maps:get(not_before_unix_ms, Info),
                        <<"delay_ms">> => maps:get(delay_ms, Info)}};
                [#{cache_hit := #{workflow_id := From}} | _] ->
                    {step_cache_hit, #{<<"cached_from">> => From}};
                [#{loop_decision := Decision} | _] ->
                    {loop_verified, #{<<"decision">> => atom_to_binary(Decision)}};
                [#{repair_decision := #{status := DecisionStatus} = Decision} | _] ->
                    {case DecisionStatus of satisfied -> repair_satisfied; blocked -> repair_blocked end,
                        #{<<"reason">> => atom_to_binary(maps:get(reason, Decision, ready)),
                          <<"group_id">> => maps:get(group_id, Decision)}};
                _ -> {task_status_changed, #{}}
            end,
            loom_workflow:save(P, Statuses, O, Event,
                Audit#{<<"task_id">> => T#task.id, <<"status">> => atom_to_binary(T#task.status)}, Held), ok;
        _ -> loom_store:commit(Store, [], Writes, [#event{project_id = T#task.project_id,
            task_id = T#task.id, type = task_status_changed, payload = #{status => T#task.status},
            at = loom_clock:now_ms()}])
    end.

%% A sleep or wait timer that is due (after any reschedule).
due(sleep_due, sleeping, D = #{task := #task{worker_type = operation}}) ->
    resume(#{<<"woke_at_unix_ms">> => loom_clock:now_ms()}, #{}, sleep_completed, D);
due(signal_timeout, waiting_signal, D = #{task := #task{worker_type = operation}}) ->
    resume(null, #{wait_outcome => timed_out}, wait_timed_out, D);
due(signal_timeout, waiting_signal, D = #{task := T, options := O}) ->
    %% `on_timeout: continue` makes the timeout a completed outcome that later
    %% steps can branch on; the default keeps failing the step.
    case loom_signal:on_timeout(T, O) of
        continue ->
            Result = #{wait_timed_out => true,
                operation_result => #{outcome => completed, output => #{<<"timed_out">> => true}}},
            transition(cast, completed, D#{task => T#task{execution_history = T#task.execution_history ++ [Result]}});
        fail -> transition(cast, failed, D)
    end;
due(sleep_due, sleeping, D = #{task := T}) ->
    Result = #{sleep_completed => true,
        operation_result => #{outcome => completed, output => #{<<"woke_at_unix_ms">> => loom_clock:now_ms()}}},
    transition(cast, completed, D#{task => T#task{execution_history = T#task.execution_history ++ [Result]}}).

timer_message(sleeping) -> sleep_due;
timer_message(waiting_signal) -> signal_timeout.
