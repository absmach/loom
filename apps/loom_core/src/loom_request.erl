%% Synchronous request/response with a running workflow. A journaled step waits in
%% code (`ctx.wait(key, name, timeout)`); a caller's request is delivered as that
%% wait's signal, and the caller then waits for the step to answer with
%% `ctx.respond(key, value)`. The reply is that response.
%%
%% The request is recorded (workflow, step, wait key, payload digest) before it is
%% delivered, so retrying the same request_id after a lost reply or crash returns
%% the same response instead of delivering again. A request is accepted only while
%% the step is waiting for that name. A caller timeout does not undo delivery.
-module(loom_request).
-include_lib("loom_store/include/loom_store.hrl").
-export([request/3]).

-define(POLL_MS, 50).

request(Instance, Context, Request) ->
    case loom_workflow:boundary(workflow_request, Context, Request) of
        ok ->
            loom_api:command(fun() ->
                Options = loom_instance:options(Instance),
                #{workflow_id := W, request_id := Id} = Request,
                case loom_workflow:lookup(Options, Context, W) of
                    {ok, _} ->
                        case loom_authorization:check(Options, request, Context, #{workflow_id => W, request => Request}) of
                            ok -> dispatch(Instance, Options, Context, Request, Id);
                            Error -> Error
                        end;
                    Error -> Error
                end
            end);
        Error -> Error
    end.

dispatch(Instance, Options, Context, Request, Id) ->
    Store = loom_services:store(Options), Key = {workflow_request, maps:get(scope, Context), Id},
    %% A retry may use a different timeout; it is the same request.
    {ok, Digest} = loom_protocol:digest(workflow_request, Request#{timeout_ms => 1}),
    Deadline = erlang:monotonic_time(millisecond) + maps:get(timeout_ms, Request),
    case loom_store:get(Store, capacity_controls, Key) of
        {ok, #capacity_control{data = #{digest := Digest} = R}} -> await(Options, R, Id, Deadline);
        {ok, _} -> err(idempotency_conflict);
        {error, not_found} ->
            case target(Store, Request) of
                {ok, TaskId, WaitKey, Revision} ->
                    R = #{version => 1, digest => Digest, workflow_id => maps:get(workflow_id, Request),
                        task_id => TaskId, key => WaitKey},
                    ok = loom_store:put(Store, capacity_controls, #capacity_control{id = Key, data = R}),
                    case deliver(Instance, Context, Request, Id, Revision, 5) of
                        ok -> await(Options, R, Id, Deadline);
                        Error ->
                            ok = loom_store:delete(Store, capacity_controls, Key),
                            Error
                    end;
                Error -> Error
            end
    end.

%% The step must be a journaled operation waiting in code for this name.
target(Store, #{workflow_id := W, step_id := Step, name := Name}) ->
    {ok, P} = loom_store:get(Store, projects, W),
    Meta = loom_workflow:metadata(P),
    case maps:find(Step, maps:get(task_ids, Meta)) of
        {ok, TaskId} ->
            case loom_store:get(Store, tasks, TaskId) of
                {ok, T = #task{worker_type = operation, status = waiting_signal}} ->
                    case [Y || #{yielded := Y = #{kind := wait, signal_name := S}} <- T#task.execution_history, S =:= Name] of
                        [] -> err(request_not_accepted);
                        Ys -> {ok, TaskId, maps:get(key, lists:last(Ys)), maps:get(revision, Meta)}
                    end;
                _ -> err(request_not_accepted)
            end;
        error -> err(not_found)
    end.

%% Deliver as the wait's signal; refresh the revision if the run moved on.
deliver(_, _, _, _, _, 0) -> err(request_not_accepted);
deliver(Instance, Context, #{workflow_id := W, step_id := Step, name := Name, value := Value} = Request, Id, Revision, Tries) ->
    Signal = #{schema_version => 1, command_id => <<"request-", Id/binary>>, workflow_id => W,
        expected_revision => Revision, step_id => Step, signal_name => Name, value => Value},
    case loom_control:signal(Instance, Context, Signal) of
        {ok, _} -> ok;
        {error, #{code := stale_revision}} ->
            {ok, P} = loom_store:get(loom_services:store(loom_instance:options(Instance)), projects, W),
            deliver(Instance, Context, Request, Id, maps:get(revision, loom_workflow:metadata(P)), Tries - 1);
        {error, #{code := Code}} when Code =:= signal_not_waiting; Code =:= wait_expired -> err(request_not_accepted);
        Error -> Error
    end.

await(Options, #{workflow_id := W, task_id := T, key := Key}, Id, Deadline) ->
    Store = loom_services:store(Options),
    case loom_store:get(Store, journal_entries, {W, T, Key}) of
        {ok, #journal_entry{data = #{response := Response}}} ->
            {ok, #{schema_version => 1, request_id => Id, workflow_id => W, response => Response}};
        _ ->
            {ok, P} = loom_store:get(Store, projects, W),
            case {lists:member(P#project.status, [completed, failed, cancelled, rejected]),
                    erlang:monotonic_time(millisecond) >= Deadline} of
                {true, _} -> err(workflow_finished_without_response);
                {_, true} -> err(request_timeout);
                _ -> timer:sleep(?POLL_MS), await(Options, #{workflow_id => W, task_id => T, key => Key}, Id, Deadline)
            end
    end.

err(Code) -> loom_workflow:error_result(Code).
