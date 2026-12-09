%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% An operation executes in a supervised worker, never in the workflow owner.
%% Effect intents are flushed before dispatch. Ambiguous effects suspend the graph.
-module(loom_operation).
-include_lib("loom_store/include/loom_store.hrl").
-export([run/2, submission/1, recovered_submission/2, execution_permissions/4, permission_snapshot/4, authorize_permissions/2]).
-callback execute(map(), map()) -> map().
-callback submit(map(), map()) -> map().
-callback inspect(map(), map()) -> map().
-callback cancel(map(), map(), map()) -> map().
-optional_callbacks([execute/2, submit/2, inspect/2, cancel/3]).

run(Envelope, WorkerOptions) ->
    Options = maps:get(workflow_options, WorkerOptions, #{}),
    loom_trace:span(maps:get(tracing, Options, false), maps:get(traceparent, Envelope, undefined),
        <<"loom.operation">>, parent, fun() -> run_operation(Envelope, WorkerOptions) end).
run_operation(Envelope, WorkerOptions) ->
    case loom_protocol:validate(operation, Envelope) of
        {ok, _} ->
            case loom_clock:now_ms() < maps:get(deadline_unix_ms, Envelope) of
                true -> execute(Envelope, WorkerOptions);
                false -> {ok, #{operation_result => failed(Envelope, <<"deadline_exceeded">>)}}
            end;
        _ -> {ok, #{operation_result => failed(Envelope, <<"invalid_input">>)}}
    end.

execute(Envelope, #{workflow_options := Options, execution_id := ExecutionId}) ->
    Store = loom_services:store(Options),
    {ok, Project} = loom_store:get(Store, projects, maps:get(workflow_id, Envelope)),
    W = loom_workflow:metadata(Project), Context = maps:get(context, W),
    {ok, #{module := Module, options := BaseOptions} = Registration} = loom_operations:find(
        {maps:get(operation, Envelope), maps:get(operation_version, Envelope)}, Options),
    %% Journaled operations receive a closure bound to this exact attempt.
    %% Every embedded operation may append to its run's output stream.
    Streaming = BaseOptions#{loom_stream => loom_stream:callback(Options, Envelope),
        loom_metadata => loom_run_metadata:callback(Options, Envelope)},
    Over = atomics:new(1, []),
    OperationOptions = case maps:get(journaled, Registration, false) of
        true -> Streaming#{loom_journal => loom_journal:callback(Options, Envelope, Over)};
        false -> Streaming
    end,
    Dispatch = maps:get(dispatch, Registration, execute),
    case execution_authority(Project, Options, Context, Envelope) of
        ok ->
            ok = loom_store:check_owner(Store),
            Result = try invoke(Dispatch, Module, Envelope, OperationOptions, Options, Context)
                catch
                    exit:shutdown -> exit(shutdown);
                    exit:{shutdown, _} = Shutdown -> exit(Shutdown);
                    throw:{submission_error, SubmissionError} -> {submission_error, SubmissionError};
                    %% A journaled sleep or wait ends the attempt; the step waits.
                    throw:{loom_journal_yield, _} when Dispatch =:= execute -> yielded(Envelope, Registration);
                    %% The run continues as a new run: this step completes.
                    throw:{loom_journal_continue, Next} when Dispatch =:= execute ->
                        (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id,
                            operation_id, generation, input_digest], Envelope))#{outcome => completed,
                            output => #{<<"continued_as">> => Next}, receipt_ref => <<"loom:continue:", Next/binary>>};
                    %% A reconcile check could not settle an uncertain effect.
                    throw:{loom_journal_unresolved, _} when Dispatch =:= execute ->
                        (failed(Envelope, <<"unresolved_effect">>))#{outcome => uncertain};
                    _:_ when Dispatch =:= submit -> {submission_error, <<"submission_failed">>};
                    _:_ -> ambiguous_dispatch(Dispatch, Envelope, <<"executor_failed">>)
                end,
            case {loom_journal:over(Over), Result} of
                %% The journal ended the attempt: whatever the code made of it,
                %% it settles as if the engine had ended the code.
                {Why, _} when Why =/= false, Dispatch =:= execute ->
                    {ok, #{operation_result => ended(Why, Envelope)}};
                {_, {submission_error, Code}} when Dispatch =:= submit ->
                    {ok, #{operation_result => ambiguous_dispatch(submit, Envelope, Code)}};
                _ -> accept_result(Dispatch, Envelope, Result, Options, Context, ExecutionId)
            end;
        _ ->
            %% A stopping or finished ancestor withholds authority before anything
            %% runs: that is the parent's cancellation arriving, not a denial.
            case loom_children:authority(Project, Options) of
                ok -> {ok, #{operation_result => failed(Envelope, <<"forbidden">>)}};
                _ -> {ok, #{operation_result => (failed(Envelope, <<"parent_stopped">>))#{outcome => cancelled}}}
            end
    end.

accept_result(Dispatch, Envelope, Result, Options, Context, ExecutionId) ->
    case {validate(Dispatch, Envelope, Result),
          completion_authority(Dispatch, Options, Context, Envelope, Result)} of
                %% Only a journaled operation may end its attempt by yielding.
                {{ok, #{outcome := yielded}}, ok} when Dispatch =/= execute ->
                    case loom_journal:journaled(Options, Envelope) of
                        true -> {ok, #{operation_result => element(2, validate(Dispatch, Envelope, Result)), execution_id => ExecutionId}};
                        false -> {ok, #{operation_result => ambiguous_dispatch(Dispatch, Envelope, <<"invalid_result">>)}}
                    end;
                {{ok, Valid0}, ok} ->
                    Valid = output_checked(Options, Envelope, Valid0),
                    Final = case {loom_clock:now_ms() < maps:get(deadline_unix_ms, Envelope), Valid} of
                        {true, _} -> Valid;
                        %% The watcher's proof that no worker ever claimed the attempt.
                        {false, #{outcome := failed, output := #{<<"reason">> := <<"not_started">>}}}
                            when Dispatch =:= remote -> Valid;
                        {false, _} -> ambiguous_dispatch(Dispatch, Envelope, <<"deadline_exceeded">>) end,
                    {ok, maps:merge(#{operation_result => Final, execution_id => ExecutionId},
                        maps:merge(acknowledged(Dispatch, Valid, acknowledged),
                            loom_budget:verified(Envelope, Final, Options, Context)))};
                {{error, _}, _} -> {ok, #{operation_result => ambiguous_dispatch(Dispatch, Envelope, <<"invalid_result">>)}};
                {_, _} -> {ok, #{operation_result => ambiguous_dispatch(Dispatch, Envelope, <<"authority_revoked">>)}}
    end.

%% Remote submit is bounded separately from external execution. The job is
%% supervised and linked to its local worker; killing it proves nothing remotely.
invoke(remote, _, Envelope, _, Options, _) ->
    loom_remote:await(Options, Envelope);
invoke(execute, Module, Envelope, OperationOptions, Options, Context) ->
    loom_measurements:invoke(execute, Module, Envelope, OperationOptions, Options, Context);
invoke(submit, Module, Envelope, OperationOptions, Options, Context) ->
    Owner = self(), Ref = make_ref(),
    Sup = loom_services:resolve(maps:get(job_sup, Options)),
    {ok, Pid} = loom_job_sup:start_job(Sup, fun() ->
        link(Owner),
        Result = try
            {ok, Current} = loom_store:get(loom_services:store(Options), projects, maps:get(workflow_id, Envelope)),
            case {execution_authority(Current, Options, Context, Envelope),
                  loom_authorization:check(Options, submit_operation, Context, Envelope)} of
                {ok, ok} ->
                    ok = loom_store:check_owner(loom_services:store(Options)),
                    {submitted, loom_activity:invoke(submit, Module, Envelope, OperationOptions, Options, Context)};
                _ -> {submission_error, <<"forbidden">>}
            end
        catch _:_ -> {submission_error, <<"submission_failed">>} end,
        Owner ! {Ref, Result}
    end),
    Monitor = monitor(process, Pid),
    Timeout = max(0, min(5000, maps:get(deadline_unix_ms, Envelope) - loom_clock:now_ms())),
    try receive
        {Ref, {submitted, Result}} -> Result;
        {Ref, {submission_error, Code}} -> throw({submission_error, Code});
        {'DOWN', Monitor, process, Pid, _} -> throw({submission_error, <<"submission_failed">>})
    after Timeout -> throw({submission_error, <<"submission_timeout">>})
    end after unlink(Pid), exit(Pid, kill), demonitor(Monitor, [flush]) end.

validate(remote, Envelope, Result) -> loom_protocol:validate_result(Envelope, Result);
validate(execute, Envelope, Result) -> loom_protocol:validate_result(Envelope, Result);
validate(submit, Envelope, Result) ->
    case loom_protocol:validate_result(Envelope, Result) of
        {ok, #{outcome := uncertain}} = Valid -> Valid;
        {ok, #{remote_ref := _, receipt_ref := _}} = Valid -> Valid;
        _ -> {error, invalid_submission}
    end.

completion_authority(remote, Options, Context, Envelope, Result) ->
    loom_authorization:check(Options, complete, Context, Envelope#{result => Result});
completion_authority(execute, Options, Context, Envelope, Result) ->
    loom_authorization:check(Options, complete, Context, completion_resource(Envelope, Result));
completion_authority(submit, Options, Context, Envelope, Result) ->
    case {loom_authorization:check(Options, submit_operation, Context, Envelope),
          loom_authorization:check(Options, submit_complete, Context, Envelope#{result => Result})} of
        {ok, ok} -> ok; _ -> denied
    end.

ended(stopped, #{effect := read_only} = Envelope) -> (failed(Envelope, <<"run_stopped">>))#{outcome => cancelled};
ended(_, Envelope) -> ambiguous(Envelope, <<"executor_failed">>).

yielded(Envelope, #{journaled := true}) ->
    (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id,
        operation_id, generation, input_digest], Envelope))#{outcome => yielded, output => null};
yielded(Envelope, _) -> ambiguous_dispatch(execute, Envelope, <<"executor_failed">>).

ambiguous_dispatch(remote, Envelope, Reason) -> (failed(Envelope, Reason))#{outcome => uncertain};
ambiguous_dispatch(execute, Envelope, Reason) -> ambiguous(Envelope, Reason);
ambiguous_dispatch(submit, Envelope, Reason) -> (failed(Envelope, Reason))#{outcome => uncertain}.

acknowledged(submit, #{remote_ref := Ref, receipt_ref := _, outcome := Outcome}, Source) ->
    #{remote_submission => #{remote_ref => Ref, status => case Outcome of uncertain -> unconfirmed; _ -> Source end, outcome => Outcome,
        observed_at => loom_clock:now_ms()}};
acknowledged(_, _, _) -> #{}.

recovered_submission(#execution{result = Stored}, Result) ->
    case {maps:get(dispatch, maps:get(adapter, Stored, #{}), execute),
          maps:get(status, maps:get(remote_submission, Stored, #{}), unconfirmed)} of
        {submit, unconfirmed} -> acknowledged(submit, Result, recovered);
        _ -> #{}
    end.

submission(#execution{result = Stored}) ->
    Remote = maps:get(remote_submission, Stored, #{}),
    Dispatch = maps:get(dispatch, maps:get(adapter, Stored, #{}), execute),
    #{dispatch => Dispatch, status => maps:get(status, Remote, case Dispatch of submit -> unconfirmed; remote -> worker_protocol; execute -> not_applicable end),
        outcome => maps:get(outcome, Remote, null), handle_available => maps:is_key(remote_ref, Remote),
        observed_at_unix_ms => maps:get(observed_at, Remote, null)}.

%% A completed output that does not satisfy the step's `output_schema` fails the
%% attempt instead, retryably (the step's `retry` policy reruns it). Usage and
%% receipt stay: the work was done, its answer is unusable.
output_checked(Options, Envelope, #{outcome := completed, output := Output} = Result) ->
    case loom_store:get(loom_services:store(Options), projects, maps:get(workflow_id, Envelope)) of
        {ok, P} ->
            case loom_workflow:step(P, maps:get(task_id, Envelope)) of
                #{output_schema := Schema} ->
                    case loom_input_schema:check(Schema, Output) of
                        ok -> Result;
                        {error, Path, Reason} ->
                            Refused = #{<<"reason">> => <<"output_schema_mismatch">>, <<"path">> => Path,
                                <<"error">> => loom_input_schema:describe(Reason)},
                            Small = case iolist_size(json:encode(Refused)) =< maps:get(max_output_bytes, Envelope) of
                                true -> Refused;
                                false -> #{<<"reason">> => <<"output_schema_mismatch">>}
                            end,
                            Result#{outcome => failed, output => Small, retryable => true}
                    end;
                _ -> Result
            end;
        _ -> Result
    end;
output_checked(_, _, Result) -> Result.

failed(Envelope, Reason) ->
    (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id,
        operation_id, generation, input_digest], Envelope))#{outcome => failed, output => case maps:get(max_output_bytes, Envelope) >= byte_size(Reason) + 13 of
            true -> #{<<"reason">> => Reason}; false -> 0 end}.

%% Preserve the existing read-only policy contract. Effect completion additionally
%% presents the correlated result so the host can verify its receipt and evidence.
completion_resource(#{effect := read_only} = Envelope, _) -> Envelope;
completion_resource(Envelope, Result) -> Envelope#{result => Result}.

ambiguous(#{effect := read_only} = Envelope, Reason) -> failed(Envelope, Reason);
ambiguous(Envelope, Reason) -> (failed(Envelope, Reason))#{outcome => uncertain}.

execution_authority(P = #project{status = active}, Options, Context, Envelope) ->
    execution_permissions(P, Options, Context, Envelope);
execution_authority(_, _, _, _) -> denied.

%% Worker claim/start/renew use the same retry, repair and execution grants.
%% Durable receipt replay is independent of the workflow's current lifecycle.
execution_permissions(P, Options, Context, Envelope) ->
    Snapshot = loom_store:read_transaction(loom_services:store(Options), fun() ->
        permission_snapshot(P, Options, Context, Envelope)
    end),
    authorize_permissions(Snapshot, Options).

%% Read all durable evidence before entering the non-reentrant policy callback.
%% Remote authorized transactions retain the instance writer lock across both.
permission_snapshot(P, Options, Context, Envelope) ->
    case {loom_continuation:retry_permissions(P, Envelope, Options),
            loom_progress_guard:execution_permission(P, Envelope, Options),
            loom_children:authority(P, Options)} of
        {{ok, Retry}, {ok, Repair}, ok} -> {ok, Retry ++ Repair ++ [{execute, Context, Envelope}]};
        _ -> denied
    end.

authorize_permissions({ok, Checks}, Options) -> authorize_checks(Checks, Options);
authorize_permissions(_, _) -> denied.
authorize_checks([], _) -> ok;
authorize_checks([{Action, Context, Resource} | Rest], Options) ->
    case loom_authorization:check(Options, Action, Context, Resource) of
        ok -> authorize_checks(Rest, Options);
        _ -> denied
    end.
