%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Recovers committed intents through explicit inspect/cancel callbacks. Jobs are supervised,
%% bounded and fenced by their durable command ID; restart never repeats a check.
-module(loom_reconciler).
-behaviour(gen_server).
-include_lib("loom_store/include/loom_store.hrl").
-export([start_link/2, projection/1, resolve/5]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link(Registry, Options) -> gen_server:start_link(?MODULE, {Registry, Options}, []).
init({Registry, Options}) ->
    case loom_recovery:check(Options,execute) of ok->recover_pending(Options,50);_->ok end,
    {ok, #{registry => Registry, options => Options, jobs => #{}}}.

%% A store momentarily overloaded or unreachable delays startup rather than
%% crashing it, which would restart the instance; every step is safe to repeat.
recover_pending(Options, Tries) ->
    case loom_api:background(fun() -> recover_pending_from(Options, first), done end, skipped) of
        done -> ok;
        skipped when Tries > 1 -> timer:sleep(200), recover_pending(Options, Tries - 1);
        skipped -> recover_pending_from(Options, first)
    end.

recover_pending_from(Options, After) ->
    {Rows, Next} = loom_store:reconciliation_page(loom_services:store(Options), After, 128),
    %% The page's read transaction has ended. Each record rechecks the command
    %% identity under its own write transaction; no external callback is replayed.
    lists:foreach(fun(E) ->
        #{reconciliation := #{command_id := Id}} = E#execution.result,
        record(Options, E#execution.id, Id, {error, interrupted})
    end, Rows),
    case Next of done -> ok; _ -> recover_pending_from(Options, Next) end.

handle_call({Action, Context, Command}, _, S = #{options := Options, jobs := Jobs})
        when Action =:= reconcile; Action =:= cancel_effect ->
    case prepare(Action, Options, Context, Command, map_size(Jobs) < 8) of
        {replay, Reply} -> {reply, {ok, Reply}, S};
        {start, Reply, E, Entry} ->
            Owner = self(), Envelope = maps:get(intent, E#execution.result),
            Sup = loom_services:resolve({loom_service, maps:get(registry, S), loom_job_sup}),
            case loom_job_sup:start_job(Sup, fun() ->
                Result = case loom_authorization:check(Options, Action, Context,
                        #{workflow_id => maps:get(workflow_id, Command), command => Command}) of
                    ok ->
                        ok = loom_store:check_owner(loom_services:store(Options)),
                        invoke(Action, Envelope, Command, Entry#{remote_options => Options});
                    _ -> {error, forbidden}
                end,
                Owner ! {inspected, self(), Result}
            end) of
                {ok, Pid} ->
                    Ref = monitor(process, Pid), Timer = erlang:send_after(5000, self(), {inspection_timeout, Pid}),
                    Job = #{attempt_id => E#execution.id, command_id => maps:get(command_id, Command),
                        action => Action, context => Context, command => Command, envelope => Envelope, monitor => Ref, timer => Timer},
                    {reply, {ok, Reply}, S#{jobs => Jobs#{Pid => Job}}};
                _ ->
                    persist(Options, E#execution.id, maps:get(command_id, Command), {error, inspection_unavailable}, #{}),
                    {reply, {ok, Reply}, S}
            end;
        Error -> {reply, Error, S}
    end;
handle_call(_, _, S) -> {reply, {error, unknown_call}, S}.
handle_cast(_, S) -> {noreply, S}.
handle_info({inspected, Pid, Result}, S) -> {noreply, finish(Pid, Result, S)};
handle_info({inspection_timeout, Pid}, S) -> {noreply, finish(Pid, {error, inspection_timeout}, S)};
handle_info({'DOWN', _, process, Pid, _}, S) -> {noreply, finish(Pid, {error, inspection_failed}, S)};
handle_info({persist, AttemptId, CommandId, Result, Usage}, S = #{options := Options}) ->
    persist(Options, AttemptId, CommandId, Result, Usage), {noreply, S};
handle_info(_, S) -> {noreply, S}.

prepare(Action, Options, Context, Command, Capacity) ->
    case loom_workflow:lookup(Options, Context, maps:get(workflow_id, Command)) of
        {ok, P} ->
            Resource = #{workflow_id => P#project.id, command => Command},
            case loom_authorization:check(Options, Action, Context, Resource) of
                ok ->
                    {ok, Digest} = loom_protocol:digest(Action, Command),
                    Store = loom_services:store(Options),
                    %% Module loading can run a host on_load function. Keep it
                    %% outside the retryable transaction and scope it to the target. A
                    %% module the host no longer registers is never loaded.
                    case loom_store:get(Store, executions, maps:get(attempt_id, Command)) of
                        {ok, #execution{project_id = PId, result = #{adapter := #{module := Module}}}}
                                when PId =:= P#project.id, is_atom(Module) ->
                            Registered = [M || #{module := M} <- maps:values(loom_operations:all(Options))],
                            _ = lists:member(Module, Registered) andalso code:ensure_loaded(Module);
                        _ -> ok
                    end,
                    loom_store:transaction(Store, fun() ->
                        {ok, Current} = loom_workflow:lookup(Options, Context, P#project.id),
                        W = loom_workflow:metadata(Current),
                        case maps:find(maps:get(command_id, Command), maps:get(commands, W)) of
                            {ok, #{digest := Digest, reply := Reply}} -> {replay, Reply};
                            {ok, _} -> err(idempotency_conflict);
                            error -> admit(Action, Options, Context, Current, Command, Digest, Capacity)
                        end
                    end);
                Error -> Error
            end;
        Error -> Error
    end.

admit(Action, Options, Context, P, Command, Digest, Capacity) ->
    W = loom_workflow:metadata(P), Store = loom_services:store(Options),
    TaskId = maps:get(maps:get(step_id, Command), maps:get(task_ids, W), undefined),
    case {maps:get(expected_revision, Command) =:= maps:get(revision, W), P#project.status,
          loom_store:get(Store, executions, maps:get(attempt_id, Command))} of
        {false, _, _} -> err(stale_revision);
        {true, ProjectStatus, {ok, E = #execution{project_id = ProjectId, task_id = TaskId}}}
                when ProjectId =:= P#project.id ->
            %% After the run ended, an uncertain attempt still holds its
            %% outstanding-operation slot (loom_store_accounting:held/1): it can
            %% still be inspected or its effect cancelled, which settles the
            %% attempt alone (see record/5).
            Unsettled = E#execution.status =:= uncertain andalso
                (ProjectStatus =:= suspended orelse finished(ProjectStatus)),
            case {Unsettled, Action =:= reconcile andalso loom_budget:pending(E)} of
                {false, false} -> case ProjectStatus of suspended -> err(attempt_not_reconcilable); _ -> err(workflow_not_suspended) end;
                _ -> admit_attempt(Action, Options, Context, P, Command, Digest, Capacity, E)
            end;
        {true, suspended, _} -> err(attempt_not_reconcilable);
        _ -> err(workflow_not_suspended)
    end.

admit_attempt(Action, Options, Context, P, Command, Digest, Capacity, E) ->
    W = loom_workflow:metadata(P),
    Check = maps:get(reconciliation, E#execution.result, #{}),
    case {maps:get(status, Check, not_checked), maps:get(checks, Check, 0) < 32, Capacity, adapter(Action, E, P, Options)} of
        {checking, _, _, _} -> err(reconciliation_in_progress);
        {_, false, _, _} -> err(reconciliation_limit_reached);
        {_, _, false, _} -> err(reconciliation_busy);
        {_, _, _, {error, Code}} -> err(Code);
        {_, _, _, {ok, Entry}} ->
            Id = maps:get(command_id, Command), Now = loom_clock:now_ms(),
            Reply = #{schema_version => 1, workflow_id => P#project.id, command_id => Id, accepted => true},
            Commands = (maps:get(commands, W))#{Id => #{digest => Digest, reply => Reply}},
            Started = (maps:without([error], Check))#{status => checking, action => Action, command_id => Id,
                checks => maps:get(checks, Check, 0) + 1, requested_at => Now,
                usage_only => E#execution.status =/= uncertain},
            Result = case Action of
                reconcile -> E#execution.result;
                cancel_effect -> (E#execution.result)#{cancellation => #{command_id => Id, requested_at => Now}}
            end,
            NextE = E#execution{result = Result#{reconciliation => Started}},
            NextP = P#project{planning_context = #{workflow => W#{commands => Commands}}},
            loom_workflow:save(NextP, maps:get(statuses, W), Options, request_event(Action),
                (audit(Context, Command))#{<<"attempt_id">> => E#execution.id}, [{executions, NextE}]),
            {start, Reply, NextE, Entry}
    end.

adapter(Action, E = #execution{result = #{intent := Envelope, adapter := #{module := Module, protocol_version := 1} = Adapter}}, P, Options)
        when is_map(Envelope), is_atom(Module) ->
    W = loom_workflow:metadata(P),
    Expected = #{instance_id => maps:get(instance_id, Options), workflow_id => E#execution.project_id,
        task_id => E#execution.task_id, attempt_id => E#execution.id, scope => maps:get(scope, maps:get(context, W))},
    Valid = maps:with(maps:keys(Expected), Envelope) =:= Expected andalso
        element(1, loom_protocol:validate(operation, Envelope)) =:= ok,
    Key = {maps:get(operation, Envelope, undefined), maps:get(operation_version, Envelope, undefined)},
    case loom_operations:find(Key, Options, undefined) of
        #{module := Module, effect := Effect} = Entry when Valid ->
            case Effect =:= maps:get(effect, Envelope) andalso
                 maps:get(dispatch, Entry, execute) =:= maps:get(dispatch, Adapter, execute) of
                true when map_get(dispatch, Adapter) =:= remote -> {ok, Entry};
                true -> supported(Action, Module, Effect, E#execution.result, recovery_options(E, Entry)); false -> {error, incompatible_adapter}
            end;
        _ -> {error, incompatible_adapter}
    end;
adapter(Action, _, _, _) -> {error, unsupported(Action)}.

recovery_options(#execution{result = #{remote_submission := #{remote_ref := Ref}}}, Entry) ->
    Entry#{options => (maps:get(options, Entry))#{loom_remote_ref => Ref}};
recovery_options(_, Entry) -> Entry#{options => maps:remove(loom_remote_ref, maps:get(options, Entry))}.

%% An operator's statement of an uncertain attempt's outcome (resolve_step on a
%% suspended run, or on a finished one to release its slot). Recorded as an inspection's definite result would be, so
%% resume, retry and cancel treat it alike, but its receipt and the run's
%% `workflow_step_resolved` event say who stated it and why: it is not evidence.
resolve(P, Options, Context, Command, {resolve_uncertain, TaskId, AttemptId, Outcome, Output}) ->
    Store = loom_services:store(Options),
    loom_store:transaction(Store, fun() ->
        {ok, E} = loom_store:get(Store, executions, AttemptId),
        {ok, T} = loom_store:get(Store, tasks, TaskId),
        Now = loom_clock:now_ms(), Id = maps:get(command_id, Command),
        Actor = maps:get(id, maps:get(actor, Context)), Reason = maps:get(reason, Command),
        Identity = maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id,
            operation_id, generation, input_digest], maps:get(intent, E#execution.result, #{})),
        Result = Identity#{outcome => Outcome, output => Output, receipt_ref => <<"loom:resolved:", Id/binary>>},
        Resolved = #{command_id => Id, actor_id => Actor, reason => Reason, at => Now},
        Check = maps:get(reconciliation, E#execution.result, #{}),
        NextE = E#execution{status = Outcome, finished_at = Now, result = (E#execution.result)#{
            operation_result => Result, resolved => Resolved,
            reconciliation => Check#{status => checked, action => resolve, outcome => Outcome, checked_at => Now}}},
        NextT = T#task{status = Outcome, execution_history = T#task.execution_history ++
            [#{operation_result => Result, resolved => Resolved}]},
        W = loom_workflow:metadata(P),
        Audit = #{<<"actor_id">> => Actor, <<"command_id">> => Id, <<"step_id">> => maps:get(step_id, Command),
            <<"attempt_id">> => AttemptId, <<"outcome">> => atom_to_binary(Outcome), <<"reason">> => Reason,
            <<"expected_revision">> => maps:get(expected_revision, Command, null)},
        %% After the run ended the statement settles the attempt alone.
        {Statuses, Tasks} = case finished(P#project.status) of
            true -> {maps:get(statuses, W), []};
            false -> {(maps:get(statuses, W))#{TaskId => Outcome}, [{tasks, NextT}]}
        end,
        {ok, loom_workflow:save(P, Statuses, Options, workflow_step_resolved,
            Audit, [{executions, NextE} | Tasks])}
    end).

finished(Status) -> lists:member(Status, [completed, failed, cancelled, rejected]).

request_event(reconcile) -> operation_reconciliation_requested;
request_event(cancel_effect) -> operation_cancellation_requested.
unsupported(reconcile) -> inspection_unsupported;
unsupported(cancel_effect) -> cancellation_unsupported.

supported(cancel_effect, _, _, #{cancellation := _}, _) -> {error, effect_cancellation_requested};
supported(cancel_effect, _, _, #{adapter := Adapter}, _) when not is_map_key(cancellation_supported, Adapter) ->
    {error, cancellation_unsupported};
supported(cancel_effect, _, _, #{adapter := #{cancellation_supported := false}}, _) ->
    {error, cancellation_unsupported};
supported(Action, Module, Effect, _, Entry) ->
    {Function, Arity} = case Action of reconcile -> {inspect, 2}; cancel_effect -> {cancel, 3} end,
    case {erlang:function_exported(Module, Function, Arity), Action, Effect} of
        {true, _, _} -> {ok, Entry};
        %% A read declared free of effects is safe to repeat: Loom answers for it.
        {false, reconcile, read_only} -> {ok, Entry#{read_only_inspection => true}};
        _ -> {error, unsupported(Action)}
    end.

invoke(cancel_effect, Envelope, _, #{dispatch := remote, remote_options := Options}) ->
    loom_remote:request_cancel(Options, maps:get(attempt_id, Envelope)),
    {ok, loom_remote:inspect(Options, Envelope)};
invoke(reconcile, Envelope, Command, #{dispatch := remote, remote_options := Options, module := Module} = Entry) ->
    case loom_remote:report(Options, Envelope) of
        {reported, Result} -> {ok, Result};
        %% No worker ever had permission to execute it: Loom's own proof.
        unstarted ->
            Id = maps:get(attempt_id, Envelope),
            ok = loom_remote:request_cancel(Options, Id),
            {ok, E} = loom_store:get(loom_services:store(Options), executions, Id),
            {ok, Proof} = loom_remote:unstarted_cancellation(E),
            {ok, Proof};
        %% A runtime session may still be acting: only the worker can tell.
        runtime_live -> {ok, loom_remote:inspect(Options, Envelope)};
        %% No worker report: the host may still check the system the operation
        %% acted on, as it does for an embedded attempt.
        none ->
            case code:ensure_loaded(Module) =:= {module, Module} andalso erlang:function_exported(Module, inspect, 2) of
                true -> invoke(reconcile, Envelope, Command, maps:without([dispatch, remote_options], Entry));
                false -> {ok, loom_remote:inspect(Options, Envelope)}
            end
    end;
invoke(reconcile, Envelope, _, #{read_only_inspection := true}) ->
    {ok, (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id,
        operation_id, generation, input_digest], Envelope))#{outcome => safely_retryable,
        output => #{}, receipt_ref => <<"loom:read-only">>}};
invoke(Action, Envelope, Command, #{module := Module, options := Options}) ->
    try case Action of
        reconcile -> Module:inspect(Envelope, Options);
        cancel_effect -> Module:cancel(Envelope, maps:with([command_id], Command), Options)
    end of
        Result ->
            case loom_protocol:validate_result(Envelope, Result) of
                {ok, Valid} ->
                    %% An asserted final/retry-safe outcome needs host-verifiable
                    %% evidence, including failures/cancellation of read-only work.
                    NeedsReceipt = lists:member(maps:get(outcome, Valid), [completed, failed, cancelled, safely_retryable]),
                    case NeedsReceipt andalso not maps:is_key(receipt_ref, Valid) of
                        true -> {error, invalid_inspection};
                        false -> case {maps:get(loom_remote_ref, Options, undefined), maps:get(remote_ref, Valid, undefined)} of
                            {Original, Returned} when Original =/= undefined, Returned =/= undefined, Original =/= Returned ->
                                {error, invalid_inspection};
                            _ -> {ok, Valid}
                        end
                    end;
                _ -> {error, invalid_inspection}
            end
    catch _:_ -> {error, inspection_failed} end.

finish(Pid, Result, S = #{jobs := Jobs, options := Options}) ->
    case maps:take(Pid, Jobs) of
        error -> S;
        {Job, Remaining} ->
            demonitor(maps:get(monitor, Job), [flush]), erlang:cancel_timer(maps:get(timer, Job)),
            exit(Pid, kill),
            Verified = authorize_result(Options, Job, Result),
            Usage = case Verified of
                {ok, R} -> loom_budget:verified(maps:get(envelope, Job), R, Options, maps:get(context, Job));
                _ -> #{}
            end,
            persist(Options, maps:get(attempt_id, Job), maps:get(command_id, Job), Verified, Usage),
            S#{jobs => Remaining}
    end.

authorize_result(Options, #{action := Action, context := Context, command := Command, envelope := Envelope}, {ok, Result}) ->
    case {loom_authorization:check(Options, Action, Context,
            #{workflow_id => maps:get(workflow_id, Command), command => Command}),
          loom_authorization:check(Options, completion_action(Action), Context, Envelope#{result => Result})} of
        {ok, ok} -> {ok, Result};
        _ -> {error, forbidden}
    end;
authorize_result(_, _, Error) -> Error.

completion_action(reconcile) -> reconcile_complete;
completion_action(cancel_effect) -> cancel_effect_complete.

%% An inspection's result the store sheds is recorded again shortly: the attempt
%% stays `checking` until then. Recording rechecks the command, so it is safe to repeat.
persist(Options, AttemptId, CommandId, Result, Usage) ->
    case loom_api:background(fun() -> record(Options, AttemptId, CommandId, Result, Usage), done end, skipped) of
        done -> ok;
        skipped -> erlang:send_after(500, self(), {persist, AttemptId, CommandId, Result, Usage}), ok
    end.

record(Options, AttemptId, CommandId, Result) -> record(Options, AttemptId, CommandId, Result, #{}).
record(Options, AttemptId, CommandId, Result, Usage) ->
    Store = loom_services:store(Options),
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, executions, AttemptId) of
            {ok, E = #execution{result = #{reconciliation := #{status := checking, command_id := CommandId} = Check}}} ->
                {ok, P} = loom_store:get(Store, projects, E#execution.project_id),
                W = loom_workflow:metadata(P), Now = loom_clock:now_ms(),
                {ObservedStatus, NextCheck, ObservedExtra, Data} = observation(Result, Check, Now),
                UsageOnly = maps:get(usage_only, Check, false),
                Status = case UsageOnly of true -> E#execution.status; false -> ObservedStatus end,
                Extra = case UsageOnly of true -> #{}; false -> ObservedExtra end,
                Remote = case Result of {ok, ValidResult} -> loom_operation:recovered_submission(E, ValidResult); _ -> #{} end,
                NextE = E#execution{status = Status, result = maps:merge(E#execution.result,
                    maps:merge(maps:merge(Extra#{reconciliation => NextCheck}, Remote),
                        loom_budget:first_usage(E#execution.result, Usage)))},
                %% A finished run and its steps stay as they ended: the outcome
                %% settles the attempt (and its slot) only.
                {Statuses, Tasks} = case not UsageOnly andalso not finished(P#project.status)
                        andalso lists:member(Status, [completed, failed, cancelled]) of
                    false -> {maps:get(statuses, W), []};
                    true ->
                        {ok, T} = loom_store:get(Store, tasks, E#execution.task_id),
                        NextT = T#task{status = Status, execution_history = T#task.execution_history ++ [Extra]},
                        {(maps:get(statuses, W))#{T#task.id => Status}, [{tasks, NextT}]}
                end,
                %% Evidence can settle the attempt, never resume the run. No
                %% admission message is sent to a task owner or scheduler here.
                Event = case UsageOnly of true -> operation_usage_checked; false -> operation_reconciled end,
                loom_workflow:save(P, Statuses, Options, Event,
                    Data#{<<"attempt_id">> => AttemptId, <<"command_id">> => CommandId,
                        <<"action">> => atom_to_binary(maps:get(action, Check, reconcile))},
                    [{executions, NextE} | Tasks]), ok;
            _ -> ok
        end
    end).

observation({ok, Result}, Check, Now) ->
    Outcome = maps:get(outcome, Result),
    Status = case lists:member(Outcome, [completed, failed, cancelled]) of true -> Outcome; false -> uncertain end,
    {Status, Check#{status => checked, outcome => Outcome, checked_at => Now},
        #{operation_result => Result}, #{<<"outcome">> => atom_to_binary(Outcome)}};
observation({error, Code}, Check, Now) ->
    Status = case Code of interrupted -> interrupted; _ -> failed end,
    {uncertain, Check#{status => Status, error => Code, checked_at => Now}, #{},
        #{<<"error">> => atom_to_binary(Code)}}.

projection(#execution{result = Result}) ->
    Check = maps:get(reconciliation, Result, #{}), Adapter = maps:get(adapter, Result, #{}),
    Cancellation = maps:get(cancellation, Result, #{}),
    #{supported => maps:get(inspection_supported, Adapter, false),
        cancellation_supported => maps:get(cancellation_supported, Adapter, false),
        cancellation_requested_at_unix_ms => maps:get(requested_at, Cancellation, null),
        action => maps:get(action, Check, reconcile), usage_only => maps:get(usage_only, Check, false),
        status => maps:get(status, Check, not_checked), outcome => maps:get(outcome, Check, null),
        checks => maps:get(checks, Check, 0), limit => 32,
        requested_at_unix_ms => maps:get(requested_at, Check, null),
        checked_at_unix_ms => maps:get(checked_at, Check, null), error => maps:get(error, Check, null)}.

audit(Context, Command) -> #{<<"actor_id">> => maps:get(id, maps:get(actor, Context)),
    <<"command_id">> => maps:get(command_id, Command), <<"expected_revision">> => maps:get(expected_revision, Command)}.
err(Code) -> loom_workflow:error_result(Code).
