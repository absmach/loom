%% An operation executes in a supervised worker, never in the workflow owner.
%% Durable asynchronous acceptance/reconciliation is a later protocol layer.
-module(loom_operation).
-include_lib("loom_store/include/loom_store.hrl").
-export([run/2]).
-callback execute(map(), map()) -> map().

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
    case loom_authorization:check(Options, execute, Context, Envelope) of
        ok ->
            Result = try Module:execute(Envelope, OperationOptions)
                catch _:_ -> failed(Envelope, <<"executor_failed">>) end,
            case {loom_protocol:validate_result(Envelope, Result),
                  loom_authorization:check(Options, complete, Context, Envelope)} of
                {{ok, Valid}, ok} ->
                    Final = case erlang:system_time(millisecond) < maps:get(deadline_unix_ms, Envelope) of
                        true -> Valid; false -> failed(Envelope, <<"deadline_exceeded">>) end,
                    {ok, #{operation_result => Final, execution_id => ExecutionId}};
                {{error, _}, _} -> {ok, #{operation_result => failed(Envelope, <<"invalid_result">>)}};
                {_, _} -> {ok, #{operation_result => failed(Envelope, <<"authority_revoked">>)}}
            end;
        _ -> {ok, #{operation_result => failed(Envelope, <<"forbidden">>)}}
    end.

failed(Envelope, Reason) ->
    (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id,
        operation_id, generation, input_digest], Envelope))#{outcome => failed, output => case maps:get(max_output_bytes, Envelope) >= byte_size(Reason) + 13 of
            true -> #{<<"reason">> => Reason}; false -> 0 end}.
