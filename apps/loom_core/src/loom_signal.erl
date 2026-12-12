%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Single-consumption named waits. Deadlines and command receipts are durable;
%% signal arrival never implies authority and cannot reopen a completed wait.
-module(loom_signal).
-include_lib("loom_store/include/loom_store.hrl").
-export([advance/4, deadline/2, current_deadline/2, action/3, arm/2, on_timeout/2, yield_deadline/1, yield_signal/1,
    holdable/3, refusal/3]).

%% Sleeps share the durable deadline map with waits: both commit an absolute
%% deadline when entered, clamped to the workflow deadline, and restart re-arms it.

advance(W, Statuses, Definition, Now) ->
    Deadlines = lists:foldl(fun
        (#{kind := wait, id := Id, timeout_ms := Timeout}, Acc) ->
            Task = maps:get(Id, maps:get(task_ids, W)),
            case maps:get(Task, Statuses, waiting_dependencies) =:= waiting_signal of
                true -> Acc#{Task => maps:get(Task, Acc, min(Now + Timeout, maps:get(deadline, W)))};
                false -> Acc
            end;
        (#{kind := sleep, id := Id, duration_ms := Duration}, Acc) ->
            Task = maps:get(Id, maps:get(task_ids, W)),
            case maps:get(Task, Statuses, waiting_dependencies) =:= sleeping of
                true -> Acc#{Task => maps:get(Task, Acc, min(Now + Duration, maps:get(deadline, W)))};
                false -> Acc
            end;
        (_, Acc) -> Acc
    end, maps:get(wait_deadlines, W, #{}), maps:get(steps, Definition)),
    W#{wait_deadlines => Deadlines}.

deadline(P, TaskId) -> maps:get(TaskId, maps:get(wait_deadlines, loom_workflow:metadata(P), #{}), 0).

%% A yielded operation keeps its absolute deadline in its own history, so a
%% restarted owner re-arms the same instant.
arm(#task{status = waiting_signal, worker_type = operation} = T, _) ->
    loom_clock:send_at(yield_deadline(T), self(), signal_timeout), ok;
arm(#task{status = sleeping, worker_type = operation} = T, _) ->
    loom_clock:send_at(yield_deadline(T), self(), sleep_due), ok;
arm(#task{status = waiting_signal, project_id = Id, id = TaskId}, O) ->
    {ok, P} = loom_store:get(loom_services:store(O), projects, Id),
    loom_clock:send_at(deadline(P, TaskId), self(), signal_timeout), ok;
arm(#task{status = sleeping, project_id = Id, id = TaskId}, O) ->
    {ok, P} = loom_store:get(loom_services:store(O), projects, Id),
    loom_clock:send_at(deadline(P, TaskId), self(), sleep_due), ok;
arm(_, _) -> ok.

%% An operator's reschedule_timer after the yield moves it.
yield_deadline(#task{execution_history = History}) ->
    case [D || E <- History, D <- deadlines(E)] of
        [] -> 0;
        Ds -> lists:last(Ds)
    end.

deadlines(#{rescheduled := #{deadline_unix_ms := D}}) -> [D];
deadlines(#{yielded := #{deadline_unix_ms := D}}) -> [D];
deadlines(_) -> [].

%% The step's current timer (0: none): a yielded operation's, else the run's.
current_deadline(#task{worker_type = operation} = T, _) -> yield_deadline(T);
current_deadline(#task{project_id = Id, id = TaskId}, O) ->
    case loom_store:get(loom_services:store(O), projects, Id) of
        {ok, P} -> deadline(P, TaskId);
        _ -> 0
    end.

yield_signal(#task{execution_history = History}) ->
    case [Y || #{yielded := Y = #{kind := wait}} <- History] of
        [] -> none;
        Ys -> maps:get(signal_name, lists:last(Ys))
    end.

on_timeout(#task{project_id = Id, id = TaskId}, O) ->
    case loom_store:get(loom_services:store(O), projects, Id) of
        {ok, P} -> maps:get(on_timeout, loom_workflow:step(P, TaskId), fail);
        _ -> fail
    end.

%% Only an unpause (loom_project_coordinator) resumes a step stopped at a
%% paused call: never a caller's signal.
action(_, #{signal_name := <<"loom:unpause">>}, _) -> loom_workflow:error_result(reserved_signal);
%% Answers go through the answer command, which checks their schema.
action(_, #{signal_name := <<"loom:answer">>}, _) -> loom_workflow:error_result(reserved_signal);
action(P, #{step_id := Id, signal_name := Name, value := Value} = Command, Options) ->
    W = loom_workflow:metadata(P),
    Matches = [S || S = #{id := StepId, kind := wait, signal_name := Signal} <-
        maps:get(steps, maps:get(definition, W)), StepId =:= Id, Signal =:= Name],
    Operation = [S || S = #{id := StepId, kind := operation} <- maps:get(steps, maps:get(definition, W)), StepId =:= Id],
    case {Matches, Operation} of
        {[], [_]} -> operation_action(P, W, Command, Options);
        _ -> step_action(P, W, Matches, Id, Value)
    end.

%% A journaled operation waiting in code accepts only its recorded signal name.
%% A delivery meant for one wait (`wait_key`) does not answer a later one.
operation_action(_, W, #{step_id := Id, signal_name := Name, value := Value} = Command, Options) ->
    TaskId = maps:get(Id, maps:get(task_ids, W)),
    Limit = maps:get(max_output_bytes, maps:get(limits, maps:get(definition, W))),
    case loom_store:get(loom_services:store(Options), tasks, TaskId) of
        {ok, T = #task{status = waiting_signal}} ->
            Store = loom_services:store(Options),
            %% A wait_any accepts each of its branches' names, with that branch's schema.
            {Accepted, Schema} = case loom_journal:waiting_entry(Store, T) of
                #journal_entry{data = #{key := Key}} when is_map_key(wait_key, Command), map_get(wait_key, Command) =/= Key ->
                    {false, null};
                #journal_entry{data = #{any := _} = E} ->
                    case loom_journal:any_branch_for(E, Name) of
                        none -> {false, null};
                        %% Only the child's own finish resolves a child branch.
                        #{kind := child} -> {false, null};
                        B -> {true, maps:get(signal_schema, B, null)}
                    end;
                #journal_entry{data = #{signal_schema := S}} -> {yield_signal(T) =:= Name, S};
                _ -> {yield_signal(T) =:= Name, null}
            end,
            case {Accepted, loom_clock:now_ms() < yield_deadline(T),
                    iolist_size(json:encode(Value)) =< Limit, matches(Schema, Value)} of
                {true, true, true, true} -> {ok, {signal, TaskId, Value}};
                {_, _, false, _} -> loom_workflow:error_result(output_limit_exceeded);
                {true, false, _, _} -> loom_workflow:error_result(wait_expired);
                {true, true, true, false} -> loom_workflow:error_result(signal_schema_mismatch);
                _ -> loom_workflow:error_result(signal_not_waiting)
            end;
        {ok, #task{} = T} -> not_waiting(T, Command, Options);
        _ -> loom_workflow:error_result(signal_not_waiting)
    end.

%% Why a step that is not waiting for this signal refuses it: a step whose wait
%% is over (it finished, or the named wait is done) never will, `wait_closed`;
%% one that has not reached it yet may, `signal_not_waiting`.
not_waiting(#task{status = Status} = T, Command, Options) ->
    case loom_workflow:terminal(Status) orelse closed_wait(T, Command, Options) of
        true -> loom_workflow:error_result(wait_closed);
        false -> loom_workflow:error_result(signal_not_waiting)
    end.

%% The wait this signal names (`wait_key`) is finished.
closed_wait(T, #{wait_key := Key}, Options) ->
    lists:any(fun(#journal_entry{data = #{key := K} = D}) -> K =:= Key andalso finished_wait(D) end,
        loom_store:journal_entries(loom_services:store(Options), T#task.project_id, T#task.id));
closed_wait(_, _, _) -> false.

finished_wait(#{kind := Kind, status := Status}) when Kind =:= wait; Kind =:= wait_any ->
    Status =/= waiting andalso Status =/= open;
finished_wait(_) -> false.

%% A signal held until its step waits (`wait_ms`) may go to a revision later than
%% the caller read, but only to the step's first wait for it: none of the step's
%% waits for this name (or the one `wait_key` names) may have closed already, or
%% it could answer a wait its sender never saw.
holdable(P, #{step_id := Id, signal_name := Name} = Command, Options) ->
    W = loom_workflow:metadata(P),
    case maps:find(Id, maps:get(task_ids, W)) of
        error -> false;
        {ok, TaskId} ->
            case loom_workflow:terminal(maps:get(TaskId, maps:get(statuses, W), waiting_dependencies)) of
                true -> false;
                false ->
                    Store = loom_services:store(Options),
                    Entries = loom_store:journal_entries(Store, P#project.id, TaskId),
                    not lists:any(fun(#journal_entry{data = D}) ->
                        finished_wait(D) andalso case Command of
                            #{wait_key := Key} -> maps:get(key, D) =:= Key;
                            _ -> maps:get(signal_name, D, null) =:= Name
                                orelse loom_journal:any_branch_for(D, Name) =/= none
                        end
                    end, Entries)
            end
    end;
holdable(_, _, _) -> false.

%% What a refused signal's sender needs to decide without reading the run again.
refusal(P, #{step_id := Id}, {error, Detail}) ->
    W = loom_workflow:metadata(P),
    Step = case maps:find(Id, maps:get(task_ids, W)) of
        {ok, TaskId} -> #{step_status => maps:get(TaskId, maps:get(statuses, W), waiting_dependencies)};
        error -> #{}
    end,
    {error, maps:merge(Detail#{run_status => P#project.status, revision => maps:get(revision, W)}, Step)};
refusal(_, _, Error) -> Error.

step_action(P, W, Matches, Id, Value) ->
    case Matches of
        [Step] ->
            TaskId = maps:get(Id, maps:get(task_ids, W)),
            Limit = maps:get(max_output_bytes, maps:get(limits, maps:get(definition, W))),
            case {maps:get(TaskId, maps:get(statuses, W)) =:= waiting_signal,
                    loom_clock:now_ms() < deadline(P, TaskId),
                    iolist_size(json:encode(Value)) =< Limit,
                    matches(maps:get(signal_schema, Step, null), Value)} of
                {true, true, true, true} -> {ok, {signal, TaskId, Value}};
                {_, _, false, _} -> loom_workflow:error_result(output_limit_exceeded);
                {true, false, _, _} -> loom_workflow:error_result(wait_expired);
                {true, true, true, false} -> loom_workflow:error_result(signal_schema_mismatch);
                {false, _, _, _} ->
                    case loom_workflow:terminal(maps:get(TaskId, maps:get(statuses, W))) of
                        true -> loom_workflow:error_result(wait_closed);
                        false -> loom_workflow:error_result(signal_not_waiting)
                    end
            end;
        %% No step of this run waits for this signal: none will.
        _ ->
            case lists:any(fun(#{id := StepId}) -> StepId =:= Id end, maps:get(steps, maps:get(definition, W))) of
                true -> loom_workflow:error_result(unknown_signal);
                false -> loom_workflow:error_result(unknown_step)
            end
    end.

%% A signal's value against the wait's `signal_schema` (null: anything).
matches(null, _) -> true;
matches(Schema, Value) -> loom_input_schema:check(Schema, Value) =:= ok.

