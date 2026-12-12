%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Synchronous request/response with a running workflow. A journaled step waits in
%% code (`ctx.wait(key, name, timeout)`); a caller's request is delivered as that
%% wait's signal, and the caller then waits for the step to answer with
%% `ctx.respond(key, value)`. The reply is that response.
%%
%% The request is recorded (workflow, step, wait key, payload digest) before it is
%% delivered, so retrying the same request_id after a lost reply or crash returns
%% the same response instead of delivering again. A request to a step that is not
%% waiting for that name yet (busy in a model call, sleeping, waiting for something
%% else) is queued, in arrival order, up to 32 per step, and delivered when the
%% step next waits for that name; the caller keeps waiting for the response. A
%% caller timeout does not undo delivery or queuing.
-module(loom_request).
-include_lib("loom_store/include/loom_store.hrl").
-export([request/3, take_queued/3]).

-define(POLL_MS, 50).
-define(MAX_QUEUED, 32).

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
    Key = {workflow_request, maps:get(scope, Context), Id},
    %% A retry may use a different timeout; it is the same request.
    {ok, Digest} = loom_protocol:digest(workflow_request, Request#{timeout_ms => 1}),
    Deadline = erlang:monotonic_time(millisecond) + maps:get(timeout_ms, Request),
    offer(Instance, Options, Context, Request, Id, Key, Digest, Deadline, 3).

%% Record the request and either deliver it to the step's current wait or queue
%% it for the step's next wait for that name. Deciding and recording happen in
%% one transaction, and a step that yields on a wait takes queued requests in its
%% own (take_queued/3), so a request is never missed between the two.
offer(_, _, _, _, _, _, _, _, 0) -> err(request_not_accepted);
offer(Instance, Options, Context, Request, Id, Key, Digest, Deadline, Tries) ->
    Store = loom_services:store(Options),
    Placed = loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, capacity_controls, Key) of
            {ok, #capacity_control{data = #{digest := Digest, key := WaitKey} = R}}
                    when WaitKey =/= null, not is_map_key(status, R) ->
                %% Recorded for a wait, but not (yet) known to be delivered to it: its
                %% delivery goes on elsewhere or was cut short (a restart, a lost
                %% reply). Another request may have been the one that wait took, and
                %% the response is then not for this one. Deliver it again: the run
                %% answers a signal it accepted as the first time.
                {deliver, WaitKey};
            {ok, #capacity_control{data = #{digest := Digest}}} -> recorded;
            {ok, _} -> err(idempotency_conflict);
            {error, not_found} ->
                Base = #{version => 1, digest => Digest, workflow_id => maps:get(workflow_id, Request)},
                case target(Store, Request) of
                    {ok, TaskId, WaitKey} ->
                        put(Store, Key, Base#{task_id => TaskId, key => WaitKey}),
                        {deliver, WaitKey};
                    {queue, TaskId} -> queue(Store, Key, Base#{task_id => TaskId}, Request);
                    Error -> Error
                end
        end
    end),
    case Placed of
        recorded -> await(Store, Key, Id, Deadline);
        queued -> await(Store, Key, Id, Deadline);
        {deliver, WaitKey} ->
            case deliver(Options, Context, Request, Id, WaitKey) of
                ok ->
                    ok = settle(Store, Key, WaitKey, fun(R) -> put(Store, Key, R#{status => delivered}) end),
                    await(Store, Key, Id, Deadline);
                %% The wait ended first (another delivery, a timeout): queue it
                %% for the step's next wait instead.
                {error, #{code := request_not_accepted}} ->
                    ok = settle(Store, Key, WaitKey, fun(_) -> loom_store:delete(Store, capacity_controls, Key) end),
                    offer(Instance, Options, Context, Request, Id, Key, Digest, Deadline, Tries - 1);
                %% Whether it was delivered is unknown: kept for a retry to settle.
                {error, #{durability := unknown}} = Unknown -> Unknown;
                Error ->
                    ok = settle(Store, Key, WaitKey, fun(_) -> loom_store:delete(Store, capacity_controls, Key) end),
                    Error
            end;
        Error -> Error
    end.

%% Change the record of this delivery, unless the same request sent twice at once
%% settled it first and may have queued it since.
settle(Store, Key, WaitKey, Change) ->
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, capacity_controls, Key) of
            {ok, #capacity_control{data = #{key := WaitKey} = R}} when not is_map_key(status, R) -> Change(R);
            _ -> ok
        end
    end).

%% The step must be an operation: waiting in code for this name now (deliver),
%% or not finished (queue for its next wait). Reserved wait names (the inbox,
%% answers, unpause, events) take no requests.
target(Store, #{workflow_id := W, step_id := Step, name := Name}) ->
    {ok, P} = loom_store:get(Store, projects, W),
    Meta = loom_workflow:metadata(P),
    case {maps:find(Step, maps:get(task_ids, Meta)), reserved(Name), loom_workflow:terminal(P#project.status)} of
        {error, _, _} -> err(not_found);
        {_, true, _} -> err(request_not_accepted);
        {_, _, true} -> err(request_not_accepted);
        {{ok, TaskId}, false, false} ->
            case loom_store:get(Store, tasks, TaskId) of
                {ok, T = #task{worker_type = operation, status = Status}} ->
                    case {Status, loom_journal:waiting_entry(Store, T), loom_workflow:terminal(Status)} of
                        {waiting_signal, #journal_entry{data = #{kind := wait, signal_name := Name, key := WaitKey}}, _} ->
                            {ok, TaskId, WaitKey};
                        {_, _, true} -> err(request_not_accepted);
                        _ -> {queue, TaskId}
                    end;
                _ -> err(request_not_accepted)
            end
    end.

reserved(<<"loom:", _/binary>>) -> true;
reserved(<<"event:", _/binary>>) -> true;
reserved(_) -> false.

queue(Store, Key, Base = #{workflow_id := W, task_id := TaskId}, #{name := Name, value := Value}) ->
    QueueKey = {request_queue, W, TaskId},
    Ids = queued_ids(Store, QueueKey),
    case length(Ids) >= ?MAX_QUEUED of
        true -> err(request_queue_full);
        false ->
            put(Store, Key, Base#{key => null, status => queued, name => Name, value => Value,
                queued_at_unix_ms => loom_clock:now_ms()}),
            put(Store, QueueKey, #{version => 1, ids => Ids ++ [Key]}),
            queued
    end.

%% Inside the transaction that pauses step `T` on a wait: deliver the first
%% queued request for the wait's name (in arrival order) as its signal. A request
%% the wait's `signal_schema` refuses is answered with signal_schema_mismatch and
%% the next one is tried. `Wait` is the step's waiting entry. Returns the
%% completed wait entry, or none.
take_queued(Store, #task{project_id = W, id = TaskId}, Wait) ->
    QueueKey = {request_queue, W, TaskId},
    case {queued_ids(Store, QueueKey), Wait} of
        {[], _} -> none;
        {Ids, #journal_entry{data = #{kind := wait, signal_name := Name} = E}} when is_binary(Name) ->
            Deadline = maps:get(deadline_unix_ms, E, null),
            case Deadline =:= null orelse loom_clock:now_ms() < Deadline of
                true -> take(Store, QueueKey, Ids, [], Wait);
                false -> none
            end;
        _ -> none
    end.

take(Store, QueueKey, [], Kept, _) ->
    put(Store, QueueKey, #{version => 1, ids => lists:reverse(Kept)}),
    none;
take(Store, QueueKey, [Key | Rest], Kept, Wait = #journal_entry{data = E = #{signal_name := Name, key := WaitKey}}) ->
    Schema = maps:get(signal_schema, E, null),
    case loom_store:get(Store, capacity_controls, Key) of
        {ok, #capacity_control{data = R = #{status := queued, name := Name, value := Value}}} ->
            Now = loom_clock:now_ms(),
            case Schema =:= null orelse loom_input_schema:check(Schema, Value) =:= ok of
                true ->
                    put(Store, Key, (maps:without([value], R))#{status => delivered, key => WaitKey,
                        delivered_at_unix_ms => Now}),
                    put(Store, QueueKey, #{version => 1, ids => lists:reverse(Kept) ++ Rest}),
                    {ok, Wait#journal_entry{data = E#{status => completed, result => Value,
                        finished_at_unix_ms => Now, wait_outcome => signalled}}, []};
                false ->
                    put(Store, Key, (maps:without([value], R))#{status => rejected, error => signal_schema_mismatch}),
                    take(Store, QueueKey, Rest, Kept, Wait)
            end;
        {ok, #capacity_control{data = #{status := queued}}} -> take(Store, QueueKey, Rest, [Key | Kept], Wait);
        _ -> take(Store, QueueKey, Rest, Kept, Wait)
    end.

queued_ids(Store, QueueKey) ->
    case loom_store:get(Store, capacity_controls, QueueKey) of
        {ok, #capacity_control{data = #{ids := Ids}}} -> Ids;
        _ -> []
    end.

put(Store, Key, Data) -> ok = loom_store:put(Store, capacity_controls, #capacity_control{id = Key, data = Data}).

%% Deliver as the signal of the wait the request was recorded for, never of a
%% later wait for the same name: its response is read from that wait.
deliver(Options, Context, #{workflow_id := W, step_id := Step, name := Name, value := Value}, Id, WaitKey) ->
    Signal = #{schema_version => 1, command_id => <<"request-", Id/binary>>, workflow_id => W,
        step_id => Step, signal_name => Name, wait_key => WaitKey, value => Value},
    {loom_service, Registry, _} = maps:get(job_sup, Options),
    case loom_control:deliver(signal, Registry, Options, Context, Signal) of
        {ok, _} -> ok;
        %% Accepted before an upgrade, which recorded the same signal differently:
        %% the request itself is known to be the same.
        {error, #{code := idempotency_conflict}} -> ok;
        {error, #{code := Code}} when Code =:= signal_not_waiting; Code =:= wait_expired; Code =:= wait_closed;
                Code =:= stale_revision ->
            err(request_not_accepted);
        Error -> Error
    end.

%% Wait for the response. A queued request waits to be delivered first; if its
%% step or run finishes before that, it was never delivered (request_not_accepted).
await(Store, Key, Id, Deadline) ->
    {ok, #capacity_control{data = R = #{workflow_id := W, task_id := T}}} = loom_store:get(Store, capacity_controls, Key),
    case {maps:get(status, R, delivered), maps:get(key, R)} of
        {rejected, _} -> err(maps:get(error, R));
        {queued, _} ->
            {ok, P} = loom_store:get(Store, projects, W),
            Finished = loom_workflow:terminal(P#project.status) orelse
                case loom_store:get(Store, tasks, T) of
                    {ok, #task{status = S}} -> loom_workflow:terminal(S);
                    _ -> true
                end,
            case {Finished, erlang:monotonic_time(millisecond) >= Deadline} of
                {true, _} -> err(request_not_accepted);
                {_, true} -> err(request_timeout);
                _ -> timer:sleep(?POLL_MS), await(Store, Key, Id, Deadline)
            end;
        {_, WaitKey} ->
            case loom_store:get(Store, journal_entries, {W, T, WaitKey}) of
                {ok, #journal_entry{data = #{response := Response}}} ->
                    {ok, #{schema_version => 1, request_id => Id, workflow_id => W, response => Response}};
                _ ->
                    {ok, P} = loom_store:get(Store, projects, W),
                    case {loom_workflow:terminal(P#project.status), erlang:monotonic_time(millisecond) >= Deadline} of
                        {true, _} -> err(workflow_finished_without_response);
                        {_, true} -> err(request_timeout);
                        _ -> timer:sleep(?POLL_MS), await(Store, Key, Id, Deadline)
                    end
            end
    end.

err(Code) -> loom_workflow:error_result(Code).
