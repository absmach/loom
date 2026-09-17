%% An operation executes in a supervised worker, never in the workflow owner.
%% Effect intents are flushed before dispatch. Ambiguous effects suspend the graph.
-module(loom_operation).
-include_lib("loom_store/include/loom_store.hrl").
-export([run/2]).
-callback execute(map(), map()) -> map().
-callback inspect(map(), map()) -> map().
-callback cancel(map(), map(), map()) -> map().
-optional_callbacks([inspect/2, cancel/3]).

run(Envelope, WorkerOptions) ->
    case loom_protocol:validate(operation, Envelope) of
        {ok, _} ->
            case erlang:system_time(millisecond) < maps:get(deadline_unix_ms, Envelope) of
                true -> execute(Envelope, WorkerOptions);
                false -> {ok, #{operation_result => failed(Envelope, <<"deadline_exceeded">>)}}
            end;
        _ -> {ok, #{operation_result => failed(Envelope, <<"invalid_input">>)}}
    end.

execute(Envelope, #{workflow_options := Options, execution_id := ExecutionId}) ->
    Store = loom_services:store(Options),
    {ok, Project} = loom_store:get(Store, projects, maps:get(workflow_id, Envelope)),
    W = loom_workflow:metadata(Project), Context = maps:get(context, W),
    Registry = maps:get(operations, Options),
    #{module := Module, options := OperationOptions} = maps:get(
        {maps:get(operation, Envelope), maps:get(operation_version, Envelope)}, Registry),
    case execution_authority(Project, Options, Context, Envelope) of
        ok ->
            Result = try loom_activity:execute(Module, Envelope, OperationOptions, Options, Context)
                catch
                    exit:shutdown -> exit(shutdown);
                    exit:{shutdown, _} = Shutdown -> exit(Shutdown);
                    _:_ -> ambiguous(Envelope, <<"executor_failed">>)
                end,
            case {loom_protocol:validate_result(Envelope, Result),
                  loom_authorization:check(Options, complete, Context, completion_resource(Envelope, Result))} of
                {{ok, Valid}, ok} ->
                    Final = case erlang:system_time(millisecond) < maps:get(deadline_unix_ms, Envelope) of
                        true -> Valid; false -> ambiguous(Envelope, <<"deadline_exceeded">>) end,
                    {ok, #{operation_result => Final, execution_id => ExecutionId}};
                {{error, _}, _} -> {ok, #{operation_result => ambiguous(Envelope, <<"invalid_result">>)}};
                {_, _} -> {ok, #{operation_result => ambiguous(Envelope, <<"authority_revoked">>)}}
            end;
        _ -> {ok, #{operation_result => failed(Envelope, <<"forbidden">>)}}
    end.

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

execution_authority(#project{status = active}, Options, Context, Envelope) ->
    loom_authorization:check(Options, execute, Context, Envelope);
execution_authority(_, _, _, _) -> denied.
