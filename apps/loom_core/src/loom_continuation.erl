%% Explicit continuation of never-dispatched work after verified completion.
%% This is not retry/replay: every previously dispatched attempt must be completed.
-module(loom_continuation).
-include_lib("loom_store/include/loom_store.hrl").
-export([resume/4, bootstrap/2, contract/2, projection/2, admission/3]).

contract(Definition, Options) ->
    Registry = maps:get(operations, Options, #{}),
    Bindings = maps:from_list([{maps:get(id, S), binding(maps:get({maps:get(operation, S),
        maps:get(operation_version, S)}, Registry, missing))}
        || S = #{kind := operation} <- maps:get(steps, Definition)]),
    #{operations => Bindings, budget_enabled => maps:get(budget_microunits, Options, undefined) =/= undefined,
        policy_module => case maps:get(authorization, Options, undefined) of
            #{module := M} -> M; _ -> undefined end}.
binding(missing) -> missing;
binding(Entry) -> (maps:with([module, effect, reserve_microunits], Entry))#{dispatch => maps:get(dispatch, Entry, execute)}.

resume(Registry, Options, Context, Command) ->
    case prepare(Options, Context, Command) of
        {ready, _, _} ->
            Manager = loom_services:resolve({loom_service, Registry, loom_project_sup_sup}),
            Id = maps:get(workflow_id, Command),
            %% Only a suspended, fully quiescent run passes prepare. Terminate its
            %% stale task processes before changing durable state, then recheck.
            case loom_project_sup_sup:stop_project(Manager, Id) of
                ok -> resume_stopped(Manager, Options, Context, Command);
                _ -> err(unavailable)
            end;
        Other -> reply(Other)
    end.

resume_stopped(Manager, Options, Context, Command) ->
    case prepare(Options, Context, Command) of
        {ready, P, Digest} ->
            case commit(P, Digest, Options, Context, Command) of
                {ok, Next, Reply} ->
                    StartOptions = Options#{continuation_command => maps:get(command_id, Command)},
                    case loom_project_sup_sup:start_project(Manager, Next, [], StartOptions) of
                        {ok, _} -> ok;
                        _ -> loom_workflow:recover(Next, Options)
                    end,
                    {ok, Reply};
                Error -> Error
            end;
        Other -> reply(Other)
    end.
reply({replay, Reply}) -> {ok, Reply};
reply(Error) -> Error.

prepare(Options, Context, Command) ->
    case loom_workflow:lookup(Options, Context, maps:get(workflow_id, Command)) of
        {ok, P} ->
            case authority(Options, Context, Command, P) of
                ok ->
                    {ok, Digest} = loom_protocol:digest(resume, Command),
                    loom_store:transaction(loom_services:store(Options), fun() ->
                        {ok, Current} = loom_workflow:lookup(Options, Context, P#project.id),
                        W = loom_workflow:metadata(Current),
                        case maps:find(maps:get(command_id, Command), maps:get(commands, W)) of
                            {ok, #{digest := Digest, reply := Reply}} -> {replay, Reply};
                            {ok, _} -> err(idempotency_conflict);
                            error -> case check(Current, Options, Command) of
                                ok -> {ready, Current, Digest}; Error -> Error end
                        end
                    end);
                Error -> Error
            end;
        Error -> Error
    end.

authority(Options, Context, Command, P) ->
    W = loom_workflow:metadata(P),
    loom_authorization:check(Options, resume, Context, #{workflow_id => P#project.id,
        command => Command, definition => maps:get(definition, W)}).

check(P, Options, Command) ->
    W = loom_workflow:metadata(P),
    case maps:get(expected_revision, Command) =:= maps:get(revision, W) of
        false -> err(stale_revision);
        true -> case maps:get(reason, projection(P, Options)) of ready -> ok; Code -> err(Code) end
    end.

commit(P, Digest, Options, Context, Command) ->
    Store = loom_services:store(Options),
    loom_store:transaction(Store, fun() ->
        {ok, Current} = loom_store:get(Store, projects, P#project.id),
        case check(Current, Options, Command) of
            ok ->
                W = loom_workflow:metadata(Current), Id = maps:get(command_id, Command),
                Reply = #{schema_version => 1, workflow_id => P#project.id, command_id => Id, accepted => true},
                Commands = (maps:get(commands, W))#{Id => #{digest => Digest, reply => Reply}},
                Tasks = tasks(Current, Store),
                NextTasks = [case T#task.status of completed -> T; _ -> T#task{status = waiting_dependencies} end || T <- Tasks],
                Statuses = maps:from_list([{T#task.id, T#task.status} || T <- NextTasks]),
                Continuation = #{status => requested, command_id => Id, command => Command, context => Context,
                    count => maps:get(count, maps:get(continuation, W, #{}), 0) + 1},
                NextW = (maps:without([finished_at, stop_target], W))#{commands => Commands, continuation => Continuation},
                Next = Current#project{status = active, planning_context = #{workflow => NextW}},
                Saved = loom_workflow:save(Next, Statuses, Options, workflow_resume_requested,
                    #{<<"actor_id">> => maps:get(id, maps:get(actor, Context)), <<"command_id">> => Id,
                        <<"expected_revision">> => maps:get(expected_revision, Command)}, [{tasks, T} || T <- NextTasks]),
                {ok, Saved, Reply};
            Error -> Error
        end
    end).

%% Only this explicitly requested new tree can activate the committed request.
%% VM/tree restart lacks a pending request or its token and follows conservative
%% normal recovery. No stored resume receipt automatically replays work.
bootstrap(P, Options) ->
    W = loom_workflow:metadata(P),
    case maps:get(continuation, W, #{}) of
        #{status := requested, command_id := Id, command := Command, context := Context} ->
            case maps:get(continuation_command, Options, undefined) =:= Id andalso
                    P#project.status =:= active andalso compatible(W, Options) andalso
                    erlang:system_time(millisecond) < maps:get(deadline, W) of
                true -> case authority(Options, Context, Command, P) of
                    ok -> activate(P, Options, Id);
                    _ -> loom_workflow:recover(P, Options)
                end;
                false -> loom_workflow:recover(P, Options)
            end;
        _ -> loom_workflow:recover(P, Options)
    end.

activate(P, Options, Id) ->
    Store = loom_services:store(Options),
    Result = loom_store:transaction(Store, fun() ->
        {ok, Current} = loom_store:get(Store, projects, P#project.id),
        W = loom_workflow:metadata(Current), C = maps:get(continuation, W, #{}),
        case maps:get(status, C, none) =:= requested andalso maps:get(command_id, C, none) =:= Id
                andalso Current#project.status =:= active
                andalso erlang:system_time(millisecond) < maps:get(deadline, W) of
            true ->
                Next = Current#project{planning_context = #{workflow => W#{continuation => C#{status => activated}}}},
                Saved = loom_workflow:save(Next, maps:get(statuses, W), Options, workflow_resumed,
                    #{<<"command_id">> => Id}, []),
                {Saved, [{resume, T} || T <- tasks(Saved, Store)], none};
            false -> {interrupted, Current}
        end
    end),
    case Result of {interrupted, Current} -> loom_workflow:recover(Current, Options); _ -> Result end.

projection(P, Options) ->
    W = loom_workflow:metadata(P), Store = loom_services:store(Options),
    Attempts = attempts(P, Store), Tasks = tasks(P, Store),
    Pending = [T || T <- Tasks, T#task.status =/= completed],
    Operations = [T || T <- Pending, T#task.worker_type =:= operation],
    C = maps:get(continuation, W, #{}), Limits = maps:get(limits, maps:get(definition, W)),
    Checks = [{P#project.status =:= suspended, workflow_not_suspended},
        {maps:is_key(resume_contract, W), resume_contract_unavailable},
        {compatible(W, Options), incompatible_resume_contract},
        {erlang:system_time(millisecond) < maps:get(deadline, W), deadline_exceeded},
        {maps:get(count, C, 0) < 32, resume_limit_reached},
        {not lists:any(fun(E) -> maps:get(status, maps:get(reconciliation, E#execution.result, #{}), none) =:= checking end, Attempts), reconciliation_in_progress},
        {lists:all(fun safe_attempt/1, Attempts), incomplete_operation},
        {lists:all(fun(T) -> safe_task(T, Attempts) end, Tasks), incomplete_operation},
        {length(Attempts) + length(Operations) =< maps:get(max_steps, Limits), step_limit_reached},
        {lists:all(fun(T) -> count(T, Attempts) < maps:get(max_attempts, Limits) end, Operations), attempt_limit_reached}],
    Reason = case [Code || {false, Code} <- Checks] of [] -> ready; [Code | _] -> Code end,
    #{eligible => Reason =:= ready, reason => Reason, status => maps:get(status, C, not_requested),
        count => maps:get(count, C, 0), limit => 32, pending_steps => length(Pending),
        pending_operations => length(Operations), attempts_used => length(Attempts),
        max_steps => maps:get(max_steps, Limits), max_attempts => maps:get(max_attempts, Limits),
        deadline_unix_ms => maps:get(deadline, W)}.

safe_attempt(#execution{status = Status, result = R}) ->
    case maps:is_key(intent, R) of
        true -> Status =:= completed;
        false -> maps:is_key(capacity, R) andalso not lists:member(Status, [queued, running])
    end.
safe_task(#task{status = completed}, _) -> true;
safe_task(#task{worker_type = gate, status = Status}, _) when Status =:= rejected; Status =:= failed -> false;
safe_task(T, Attempts) -> not lists:any(fun(E) -> E#execution.task_id =:= T#task.id andalso maps:is_key(intent, E#execution.result) end, Attempts).
compatible(W, Options) -> maps:get(resume_contract, W, missing) =:= contract(maps:get(definition, W), Options).
tasks(P, Store) -> loom_store:list_by(Store, tasks, fun(T) -> T#task.project_id =:= P#project.id end).
attempts(P, Store) -> loom_store:list_by(Store, executions, fun(E) -> E#execution.project_id =:= P#project.id end).
count(T, Attempts) -> length([E || E <- Attempts, E#execution.task_id =:= T#task.id]).

%% Counts every persisted admission, including denied and undispatched attempts.
%% Called inside the enqueue transaction; no volatile counter can reset limits.
admission(P, T, Store) ->
    W = loom_workflow:metadata(P), Limits = maps:get(limits, maps:get(definition, W)),
    Attempts = attempts(P, Store), Count = count(T, Attempts),
    case {length(Attempts) < maps:get(max_steps, Limits), Count < maps:get(max_attempts, Limits)} of
        {false, _} -> {error, step_limit_reached};
        {_, false} -> {error, attempt_limit_reached};
        _ -> {ok, Count + 1}
    end.
err(Code) -> loom_workflow:error_result(Code).
