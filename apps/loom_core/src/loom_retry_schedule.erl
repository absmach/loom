%% One explicitly authorized delayed retry per workflow. No inferred retries or
%% recurring policy: a due request is consumed once or records a blocked outcome.
-module(loom_retry_schedule).
-include_lib("loom_store/include/loom_store.hrl").
-export([command/4, run_due/2, projection/1, interrupted/1]).

command(Action, Options, Context, Command) ->
    case loom_workflow:lookup(Options, Context, maps:get(workflow_id, Command)) of
        {ok, P} ->
            case authority(Action, P, Options, Context, Command) of
                ok ->
                    {ok, Digest} = loom_protocol:digest(Action, Command),
                    Store = loom_services:store(Options),
                    loom_store:transaction(Store, fun() ->
                        {ok, Current} = loom_store:get(Store, projects, P#project.id),
                        W = loom_workflow:metadata(Current),
                        case maps:find(maps:get(command_id, Command), maps:get(commands, W)) of
                            {ok, #{digest := Digest, reply := Reply}} -> {ok, Reply};
                            {ok, _} -> err(idempotency_conflict);
                            error -> case check(Action, Current, Options, Command) of
                                ok -> commit(Action, Current, Options, Context, Command, Digest);
                                Error -> Error
                            end
                        end
                    end);
                Error -> Error
            end;
        Error -> Error
    end.

authority(schedule_retry, P, Options, Context, Command) ->
    loom_continuation:authorize_retry(P, Options, Context, Command);
authority(cancel_retry, P, Options, Context, Command) ->
    loom_authorization:check(Options, cancel_retry, Context,
        #{workflow_id => P#project.id, command => Command, definition => maps:get(definition, loom_workflow:metadata(P))}).

check(schedule_retry, P, Options, Command) ->
    W = loom_workflow:metadata(P), Due = maps:get(not_before_unix_ms, Command),
    case {Due > erlang:system_time(millisecond) andalso Due < maps:get(deadline, W),
            maps:get(count, maps:get(retry_schedule, W, #{}), 0) < 32} of
        {false, _} -> err(invalid_retry_time);
        {_, false} -> err(retry_schedule_limit_reached);
        _ -> loom_continuation:check_retry(P, Options, Command)
    end;
check(cancel_retry, P, _, Command) ->
    W = loom_workflow:metadata(P),
    case maps:get(expected_revision, Command) =:= maps:get(revision, W) of
        false -> err(stale_revision);
        true -> case maps:get(retry_schedule, W, #{}) of
            #{status := scheduled, command_id := Id} ->
                case Id =:= maps:get(schedule_command_id, Command) of
                    true -> ok; false -> err(retry_schedule_not_pending) end;
            _ -> err(retry_schedule_not_pending)
        end
    end.

commit(Action, P, Options, Context, Command, Digest) ->
    W = loom_workflow:metadata(P), Id = maps:get(command_id, Command),
    Previous = maps:get(retry_schedule, W, #{}),
    {NextSchedule, Event, Audit} = case Action of
        schedule_retry ->
            Due = maps:get(not_before_unix_ms, Command),
            {#{status => scheduled, command_id => Id, command => Command, context => Context,
                not_before_unix_ms => Due, count => maps:get(count, Previous, 0) + 1},
                workflow_retry_scheduled, #{<<"not_before_unix_ms">> => Due,
                    <<"step_id">> => maps:get(step_id, Command), <<"attempt_id">> => maps:get(attempt_id, Command)}};
        cancel_retry -> {Previous#{status => cancelled}, workflow_retry_schedule_cancelled,
            #{<<"schedule_command_id">> => maps:get(schedule_command_id, Command)}}
    end,
    Reply = #{schema_version => 1, workflow_id => P#project.id, command_id => Id, accepted => true},
    Commands = (maps:get(commands, W))#{Id => #{digest => Digest, reply => Reply}},
    Next = P#project{planning_context = #{workflow => W#{retry_schedule => NextSchedule, commands => Commands}}},
    loom_workflow:save(Next, maps:get(statuses, W), Options, Event,
        Audit#{<<"actor_id">> => maps:get(id, maps:get(actor, Context)), <<"command_id">> => Id,
            <<"expected_revision">> => maps:get(expected_revision, Command)}, []),
    {ok, Reply}.

%% Polling only discovers persisted pending requests. A bounded batch is ordered
%% by due time and workflow ID; the serialized recovery owner also handles cancel.
%% This is a local-instance scan, not a fleet scheduling/indexing claim.
run_due(Registry, Options) ->
    Store = loom_services:store(Options), Now = erlang:system_time(millisecond),
    Due = loom_store:list_by(Store, projects, fun(P) ->
        case loom_workflow:metadata(P) of
            #{retry_schedule := #{status := scheduled, not_before_unix_ms := At}} -> At =< Now;
            _ -> false
        end
    end),
    Ordered = lists:sort([{maps:get(not_before_unix_ms, maps:get(retry_schedule, loom_workflow:metadata(P))), P#project.id, P} || P <- Due]),
    lists:foreach(fun({_, _, P}) ->
        #{command := C, context := Context} = maps:get(retry_schedule, loom_workflow:metadata(P)),
        case loom_continuation:fire_schedule(Registry, Options, Context, C) of
            {ok, _} -> ok;
            {error, #{code := Code}} -> blocked(P#project.id, C, Code, Options)
        end
    end, lists:sublist(Ordered, 16)).

blocked(Id, Command, Reason, Options) ->
    Store = loom_services:store(Options),
    loom_store:transaction(Store, fun() ->
        {ok, P} = loom_store:get(Store, projects, Id), W = loom_workflow:metadata(P),
        case maps:get(retry_schedule, W, #{}) of
            #{status := scheduled, command := Command} = Schedule ->
                Next = P#project{planning_context = #{workflow => W#{retry_schedule => Schedule#{status => blocked, reason => Reason}}}},
                loom_workflow:save(Next, maps:get(statuses, W), Options, workflow_retry_schedule_blocked,
                    #{<<"command_id">> => maps:get(command_id, Command), <<"reason">> => atom_to_binary(Reason)}, []);
            _ -> ok
        end
    end).

projection(W) ->
    case maps:get(retry_schedule, W, #{}) of
        #{command := C} = Schedule ->
            (maps:with([status, command_id, not_before_unix_ms, count, reason], Schedule))#{limit => 32,
                step_id => maps:get(step_id, C), attempt_id => maps:get(attempt_id, C)};
        _ -> #{status => not_scheduled, count => 0, limit => 32}
    end.

interrupted(W) ->
    case maps:get(retry_schedule, W, #{}) of
        #{status := started} = Schedule -> W#{retry_schedule => Schedule#{status => interrupted}};
        _ -> W
    end.
err(Code) -> loom_workflow:error_result(Code).
