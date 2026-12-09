%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Explicit continuation of never-dispatched work after verified completion.
%% Retry additionally requires a verified, host-authorized retry-safe certificate.
-module(loom_continuation).
-include_lib("loom_store/include/loom_store.hrl").
-export([binding/1, attempts_used/3, certificate/1, compatible/2]).
-export([resume/4, bootstrap/2, contract/2, projection/2, projection/4, admission/3, retry/4, retry_admission/2, retry_envelope/4, attempt_retry/1, retry_authority/3, retry_permissions/3, check_retry/3, authorize_retry/4, fire_schedule/4]).

contract(Definition, Options) ->
    Registry = loom_operations:all(Options),
    Bindings = maps:from_list([{maps:get(id, S), binding(maps:get({maps:get(operation, S),
        maps:get(operation_version, S)}, Registry, missing))}
        || S = #{kind := operation} <- maps:get(steps, Definition)]),
    ChildContracts = maps:from_list([{maps:get(id, S), contract(Expanded, Options)} ||
        S = #{kind := Kind, definition := D} <- maps:get(steps, Definition), Kind =:= child orelse Kind =:= map, {Expanded, _} <- [loom_loop:expand(D)]]),
    Base = #{operations => Bindings, budget_enabled => maps:get(budget_microunits, Options, undefined) =/= undefined,
        policy_module => case maps:get(authorization, Options, undefined) of
            #{module := M} -> M; _ -> undefined end},
    case map_size(ChildContracts) of 0 -> Base; _ -> Base#{children => ChildContracts} end.
binding(missing) -> missing;
%% `automatic_retry` is pinned only when declared, so existing runs keep their
%% recorded contract while a host consent change makes a run incompatible.
binding(Entry) -> (maps:with([module, effect, reserve_microunits, automatic_retry, recovery], Entry))#{dispatch => maps:get(dispatch, Entry, execute)}.

resume(Registry, Options, Context, Command) -> command(resume, Registry, Options, Context, Command).
retry(Registry, Options, Context, Command) -> command(retry, Registry, Options, Context, Command).

command(Action, Registry, Options, Context, Command) ->
    case prepare(Action, Options, Context, Command) of
        {ready, _, _} ->
            Manager = loom_services:resolve({loom_service, Registry, loom_project_sup_sup}),
            Id = maps:get(workflow_id, Command),
            %% Only a suspended, fully quiescent run passes prepare. Terminate its
            %% stale task processes before changing durable state, then recheck.
            case loom_project_sup_sup:stop_project(Manager, Id) of
                ok -> resume_stopped(Action, Manager, Options, Context, Command);
                _ -> err(unavailable)
            end;
        Other -> reply(Other)
    end.

resume_stopped(Action, Manager, Options, Context, Command) ->
    case prepare(Action, Options, Context, Command) of
        {ready, P, Digest} ->
            case commit(Action, P, Digest, Options, Context, Command) of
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

prepare(Action, Options, Context, Command) ->
    case loom_workflow:lookup(Options, Context, maps:get(workflow_id, Command)) of
        {ok, P} ->
            case authority(Action, Options, Context, Command, P) of
                ok ->
                    {ok, Digest} = loom_protocol:digest(Action, Command),
                    loom_store:transaction(loom_services:store(Options), fun() ->
                        {ok, Current} = loom_workflow:lookup(Options, Context, P#project.id),
                        W = loom_workflow:metadata(Current),
                        case maps:find(maps:get(command_id, Command), maps:get(commands, W)) of
                            {ok, #{digest := Digest, reply := Reply}} -> {replay, Reply};
                            {ok, _} -> err(idempotency_conflict);
                            error -> case check(Action, Current, Options, Command) of
                                ok -> {ready, Current, Digest}; Error -> Error end
                        end
                    end);
                Error -> Error
            end;
        Error -> Error
    end.

authority(retry, Options, Context, Command, P) ->
    case loom_store:get(loom_services:store(Options), executions, maps:get(attempt_id, Command)) of
        {ok, E = #execution{project_id = Id, result = #{intent := Envelope}}} when Id =:= P#project.id ->
            W = loom_workflow:metadata(P),
            Resource = Envelope#{result => certificate(E), command => Command, definition => maps:get(definition, W)},
            case maps:is_key(not_before_unix_ms, Command) of
                true -> case loom_authorization:check(Options, schedule_retry, Context, Resource) of
                    ok -> loom_authorization:check(Options, retry, Context, Resource); Error -> Error end;
                false -> loom_authorization:check(Options, retry, Context, Resource)
            end;
        _ -> err(attempt_not_retryable)
    end;
authority(resume, Options, Context, Command, P) ->
    W = loom_workflow:metadata(P),
    loom_authorization:check(Options, resume, Context, #{workflow_id => P#project.id,
        command => Command, definition => maps:get(definition, W)}).

check(Action, P, Options, Command) ->
    W = loom_workflow:metadata(P),
    case maps:get(expected_revision, Command) =:= maps:get(revision, W) orelse scheduled_due(W, Options, Command) of
        false -> err(stale_revision);
        true ->
            case target(Action, P, Options, Command) of
                {error, _} = Error -> Error;
                Target -> case maps:get(reason, projection_for(P, Options, Target)) of ready -> ok; Code -> err(Code) end
            end
    end.

commit(Action, P, Digest, Options, Context, Command) ->
    Store = loom_services:store(Options),
    loom_store:transaction(Store, fun() ->
        {ok, Current} = loom_store:get(Store, projects, P#project.id),
        case check(Action, Current, Options, Command) of
            ok ->
                W = loom_workflow:metadata(Current), Id = maps:get(command_id, Command),
                Reply = #{schema_version => 1, workflow_id => P#project.id, command_id => Id, accepted => true},
                Commands = (maps:get(commands, W))#{Id => #{digest => Digest, reply => Reply}},
                Tasks = tasks(Current, Store),
                %% A skipped step was decided from preserved completed outputs; keep it.
                NextTasks = [case T#task.status of completed -> T; skipped -> T; _ -> T#task{status = waiting_dependencies} end || T <- Tasks],
                Statuses = maps:from_list([{T#task.id, T#task.status} || T <- NextTasks]),
                Continuation = #{status => requested, action => Action, command_id => Id, command => Command, context => Context,
                    count => maps:get(count, maps:get(continuation, W, #{}), 0) + 1},
                {RetryW, RetryWrites, RetryAudit} = retry_commit(Action, Current, Options, Context, Command),
                NextW = (maps:without([finished_at, stop_target, admission_holds], schedule_started(RetryW, Options)))#{commands => Commands, continuation => Continuation},
                Next = Current#project{status = active, planning_context = #{workflow => NextW}},
                Saved = loom_workflow:save(Next, Statuses, Options, request_event(Action),
                    maps:merge(#{<<"actor_id">> => maps:get(id, maps:get(actor, Context)), <<"command_id">> => Id,
                        <<"expected_revision">> => maps:get(expected_revision, Command), <<"action">> => atom_to_binary(Action)},
                    RetryAudit), RetryWrites ++ [{tasks, T} || T <- NextTasks]),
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
        #{status := requested, command_id := Id, command := Command, context := Context} = C ->
            Action = maps:get(action, C, resume),
            case maps:get(continuation_command, Options, undefined) =:= Id andalso
                    P#project.status =:= active andalso compatible(W, Options) andalso
                    loom_clock:now_ms() < maps:get(deadline, W) of
                true -> case authority(Action, Options, Context, Command, P) of
                    ok -> activate(P, Options, Id);
                    _ -> loom_workflow:recover(P, Options)
                end;
                false -> loom_workflow:recover(P, Options)
            end;
        _ -> loom_remote_recovery:bootstrap(P, Options)
    end.

activate(P, Options, Id) ->
    Store = loom_services:store(Options),
    Result = loom_store:transaction(Store, fun() ->
        {ok, Current} = loom_store:get(Store, projects, P#project.id),
        W = loom_workflow:metadata(Current), C = maps:get(continuation, W, #{}),
        case maps:get(status, C, none) =:= requested andalso maps:get(command_id, C, none) =:= Id
                andalso Current#project.status =:= active
                andalso loom_clock:now_ms() < maps:get(deadline, W) of
            true ->
                Next = Current#project{planning_context = #{workflow => W#{continuation => C#{status => activated}}}},
                Saved = loom_workflow:save(Next, maps:get(statuses, W), Options, workflow_resumed,
                    #{<<"command_id">> => Id, <<"action">> => atom_to_binary(maps:get(action, C, resume))}, []),
                {Saved, [{resume, T} || T <- tasks(Saved, Store)], none};
            false -> {interrupted, Current}
        end
    end),
    case Result of {interrupted, Current} -> loom_workflow:recover(Current, Options); _ -> Result end.

projection(P, Options) ->
    Store = loom_services:store(Options),
    projection(P, Options, attempts(P, Store), tasks(P, Store)).

%% Query snapshots have already fetched the exact workflow's attempts/tasks.
%% Reuse that coherent set instead of scanning the instance for every check.
projection(P, Options, Attempts, Tasks) ->
    Base = projection_for(P, Options, none, Attempts, Tasks),
    Base#{retry => retry_projection(P, Options, Attempts, Tasks), retry_schedule => loom_retry_schedule:projection(loom_workflow:metadata(P))}.

projection_for(P, Options, Target) ->
    Store = loom_services:store(Options),
    projection_for(P, Options, Target, attempts(P, Store), tasks(P, Store)).

projection_for(P, Options, Target, Attempts, Tasks) ->
    W = loom_workflow:metadata(P),
    Pending = [T || T <- Tasks, T#task.status =/= completed, T#task.status =/= skipped],
    Counted = counted(Attempts),
    Operations = [T || T <- Pending, T#task.worker_type =:= operation],
    C = maps:get(continuation, W, #{}), Limits = maps:get(limits, maps:get(definition, W)),
    AdmissionCheck = case Target of none -> loom_admission_hold:check(P, Options); _ -> ready end,
    Checks = [{not schedule_pending(W, Options), retry_already_scheduled},
        {P#project.status =:= suspended, workflow_not_suspended},
        {maps:is_key(resume_contract, W), resume_contract_unavailable},
        {compatible(W, Options), incompatible_resume_contract},
        {AdmissionCheck =:= ready, AdmissionCheck},
        {budget_known(P, Operations, Options), budget_history_unknown},
        {loom_clock:now_ms() < maps:get(deadline, W), deadline_exceeded},
        {maps:get(count, C, 0) < 32, resume_limit_reached},
        {not lists:any(fun(E) -> maps:get(status, maps:get(reconciliation, E#execution.result, #{}), none) =:= checking end, Attempts), reconciliation_in_progress},
        {lists:all(fun(E) -> safe_attempt(E, Target) end, Attempts), incomplete_operation},
        {lists:all(fun(T) -> safe_task(T, Attempts, Target) end, Tasks), incomplete_operation},
        {steps_used(Counted) + length(Operations) =< maps:get(max_steps, Limits), step_limit_reached},
        {lists:all(fun(T) -> count(T, Counted) < maps:get(max_attempts, Limits) end, Operations), attempt_limit_reached}],
    Reason = case [Code || {false, Code} <- Checks] of [] -> ready; [Code | _] -> Code end,
    #{eligible => Reason =:= ready, reason => Reason, status => maps:get(status, C, not_requested),
        count => maps:get(count, C, 0), limit => 32, pending_steps => length(Pending),
        pending_operations => length(Operations), attempts_used => length(Attempts),
        max_steps => maps:get(max_steps, Limits), max_attempts => maps:get(max_attempts, Limits),
        deadline_unix_ms => maps:get(deadline, W)}.

safe_attempt(#execution{id = Id}, #execution{id = Id}) -> true;
safe_attempt(E = #execution{status = superseded}, _) -> is_map(certificate(E));
%% A definite failure already replaced by an automatic retry has no effect left
%% to settle; every other attempt keeps the original rule below.
safe_attempt(E = #execution{status = failed, result = #{automatic_retry := _}}, _) -> loom_retry:retried(E);
safe_attempt(#execution{status = yielded}, _) -> true;
%% A remote attempt cancelled before any worker started it carries Loom's own
%% proof that it never ran: there is no effect to settle.
safe_attempt(E = #execution{status = Status, result = R}, _) ->
    case maps:is_key(intent, R) of
        true -> Status =:= completed orelse (Status =:= cancelled andalso loom_remote:unstarted_cancellation(E) =/= false);
        false -> maps:is_key(capacity, R) andalso not lists:member(Status, [queued, running])
    end.
safe_task(#task{status = completed}, _, _) -> true;
safe_task(#task{status = skipped}, _, _) -> true;
safe_task(#task{worker_type = gate, status = Status}, _, _) when Status =:= rejected; Status =:= failed -> false;
safe_task(#task{id = Id}, _, #execution{task_id = Id}) -> true;
safe_task(T, Attempts, _) -> not lists:any(fun(E) -> E#execution.task_id =:= T#task.id andalso
    maps:is_key(intent, E#execution.result) andalso not loom_retry:retried(E)
    andalso E#execution.status =/= yielded andalso loom_remote:unstarted_cancellation(E) =:= false end, Attempts).

%% The host still runs the operations and policy the run started with. Whether
%% there was a budget then does not matter (the contract records it for older
%% versions): an operator sets and lifts it while runs are active, and each
%% attempt is admitted by the budget of its time.
compatible(W, Options) ->
    maps:get(loop_version, W, 1) =:= 1 andalso
    same_contract(maps:get(resume_contract, W, missing), contract(maps:get(definition, W), Options)).

same_contract(#{} = A, #{} = B) -> unbudgeted(A) =:= unbudgeted(B);
same_contract(_, _) -> false.

unbudgeted(C) ->
    case maps:remove(budget_enabled, C) of
        #{children := Children} = Own -> Own#{children => maps:map(fun(_, Child) -> unbudgeted(Child) end, Children)};
        Own -> Own
    end.

%% A budget set after work of unknown cost admits nothing: the resumed run would
%% fail at once, so it stays suspended until the cost is known or the budget lifted.
budget_known(#project{status = suspended} = P, [_ | _], Options) ->
    loom_budget_control:limit(Options) =:= undefined orelse
        not maps:get(unknown, loom_store:budget_totals(loom_services:store(Options), P#project.id));
budget_known(_, _, _) -> true.

tasks(P, Store) -> loom_store:workflow_records(Store, tasks, P#project.id).
attempts(P, Store) -> loom_store:workflow_records(Store, executions, P#project.id).
count(T, Attempts) -> length([E || E <- Attempts, E#execution.task_id =:= T#task.id]).

%% Called inside the enqueue transaction; no volatile counter can reset limits.
admission(P, T, Store) ->
    W = loom_workflow:metadata(P), Limits = maps:get(limits, maps:get(definition, W)),
    All = attempts(P, Store), Attempts = counted(All),
    case {steps_used(Attempts) < maps:get(max_steps, Limits), count(T, Attempts) < maps:get(max_attempts, Limits)} of
        {false, _} -> {error, step_limit_reached};
        {_, false} -> {error, attempt_limit_reached};
        _ -> {ok, count(T, All) + 1}
    end.

%% `max_steps` bounds how far a run may grow: its steps, their loop iterations and
%% the attempts a person asks for. An attempt the engine replaced by itself (a retry
%% policy, a lost worker) repeats a step rather than adding one; `max_attempts`
%% bounds those for each step.
steps_used(Attempts) -> length([E || E <- Attempts, not loom_retry:retried(E)]).

%% Attempts of one step that count toward its limits.
attempts_used(P, T, Store) -> count(T, counted(attempts(P, Store))).

%% The attempts the step and attempt limits count: those that tried the step. Not a
%% yield (a journaled sleep or wait, bounded separately), and not one that never ran:
%% denied by the budget or a capacity limit, or cancelled before it started, as a pause
%% or a restart does. So a run with max_attempts 1 can be paused, held and resumed.
%% All of them still advance the attempt number.
counted(Attempts) -> [E || E <- Attempts, tried(E)].
tried(#execution{status = Status}) when Status =:= yielded; Status =:= denied -> false;
tried(E = #execution{status = cancelled, result = R}) ->
    maps:is_key(intent, R) andalso loom_remote:unstarted_cancellation(E) =:= false;
tried(_) -> true.
err(Code) -> loom_workflow:error_result(Code).

request_event(resume) -> workflow_resume_requested;
request_event(retry) -> workflow_retry_requested.

target(resume, _, _, _) -> none;
target(retry, P, Options, Command) ->
    Store = loom_services:store(Options), W = loom_workflow:metadata(P),
    TaskId = maps:get(maps:get(step_id, Command), maps:get(task_ids, W), missing),
    case loom_store:get(Store, executions, maps:get(attempt_id, Command)) of
        {ok, E = #execution{project_id = Id, task_id = TaskId}} when Id =:= P#project.id ->
            case valid_target(E, tasks(P, Store), attempts(P, Store)) of
                true -> E; false -> err(attempt_not_retryable)
            end;
        _ -> err(attempt_not_retryable)
    end.

%% A successful inspection is evidence, never automatic permission to retry.
%% Once superseded, freeze that certificate so later usage-only checks cannot
%% reinterpret the operation outcome or erase the original retry provenance.
certificate(#execution{status = superseded, result = #{retry := #{certificate := R}}}) -> R;
certificate(#execution{result = #{reconciliation := #{status := checked, outcome := safely_retryable},
        operation_result := R = #{outcome := safely_retryable, receipt_ref := _}}}) -> R;
certificate(_) -> undefined.

valid_target(E, Tasks, Attempts) ->
    R = certificate(E), Intent = maps:get(intent, E#execution.result, undefined),
    lists:member(E#execution.status, [uncertain, superseded]) andalso is_map(R) andalso is_map(Intent)
        andalso maps:is_key(receipt_ref, R) andalso maps:get(outcome, R) =:= safely_retryable
        andalso element(1, loom_protocol:validate_result(Intent, R)) =:= ok
        andalso lists:any(fun(T) -> T#task.id =:= E#execution.task_id andalso
            T#task.worker_type =:= operation andalso T#task.status =/= completed end, Tasks)
        andalso not lists:any(fun(Newer) -> Newer#execution.task_id =:= E#execution.task_id
            andalso Newer#execution.attempt > E#execution.attempt
            andalso maps:is_key(intent, Newer#execution.result) end, Attempts).

retry_projection(P, Options, Attempts, Tasks) ->
    Candidates = [E || E <- Attempts, valid_target(E, Tasks, Attempts)],
    Projections = [begin
        Base = projection_for(P, Options, E, Attempts, Tasks),
        [T] = [Task || Task <- Tasks, Task#task.id =:= E#execution.task_id],
        (maps:with([eligible, reason], Base))#{step_id => T#task.title, attempt_id => E#execution.id,
            next_attempt => count(T, Attempts) + 1}
    end || E <- Candidates],
    case [R || R = #{eligible := true} <- Projections] ++ Projections of
        [First | _] -> First;
        [] -> #{eligible => false, reason => attempt_not_retryable, step_id => null, attempt_id => null, next_attempt => null}
    end.

retry_commit(resume, P, _, _, _) -> {loom_workflow:metadata(P), [], #{}};
retry_commit(retry, P, Options, Context, Command) ->
    E = target(retry, P, Options, Command), W = loom_workflow:metadata(P),
    Id = maps:get(command_id, Command),
    Proof = #{certificate => certificate(E), command_id => Id,
        requested_at => loom_clock:now_ms()},
    %% A repeated authorization after interrupted activation keeps the first
    %% supersession receipt, while the workflow command log retains every request.
    Frozen = maps:get(retry, E#execution.result, Proof),
    NextE = E#execution{status = superseded, result = (E#execution.result)#{retry => Frozen}},
    Pending = #{task_id => E#execution.task_id, attempt_id => E#execution.id, command => Command, context => Context},
    {W#{pending_retry => Pending}, [{executions, NextE}],
        #{<<"step_id">> => maps:get(step_id, Command), <<"attempt_id">> => E#execution.id}}.

retry_admission(P, T) ->
    case maps:get(pending_retry, loom_workflow:metadata(P), none) of
        #{task_id := Id, attempt_id := Attempt} when Id =:= T#task.id -> #{retry_of => Attempt};
        _ -> #{}
    end.

retry_envelope(P, #execution{result = #{retry_of := Attempt}}, Base, Options) ->
    Store = loom_services:store(Options),
    {ok, E} = loom_store:get(Store, executions, Attempt),
    #{intent := Original} = E#execution.result,
    #{command := Command, context := Context} = maps:get(pending_retry, loom_workflow:metadata(P)),
    case maps:get(input_digest, Base) =:= maps:get(input_digest, Original) of
        false -> err(incompatible_retry_input);
        true -> case authority(retry, Options, Context, Command, P) of
            ok ->
                Proof = (maps:with([attempt_id, operation_id, generation], Original))#{receipt_ref => maps:get(receipt_ref, certificate(E))},
                {ok, Base#{retry_of => Proof}};
            Error -> Error
        end
    end;
retry_envelope(_, _, Base, _) -> {ok, Base}.

attempt_retry(#execution{status = superseded, result = #{retry := #{command_id := Id}}}) ->
    #{status => superseded, command_id => Id};
attempt_retry(#execution{result = #{retry_of := Id}}) -> #{status => retry, previous_attempt_id => Id};
attempt_retry(E = #execution{result = #{automatic_retry := _}}) ->
    (loom_retry:projection(E))#{status => automatic_retry};
attempt_retry(_) -> #{status => original}.

retry_permissions(P, #{retry_of := _}, Options) ->
    W = loom_workflow:metadata(P),
    #{command := Command, context := Context} = maps:get(pending_retry, W),
    case loom_store:get(loom_services:store(Options), executions, maps:get(attempt_id, Command)) of
        {ok, E = #execution{project_id = Id, result = #{intent := Envelope}}} when Id =:= P#project.id ->
            Resource = Envelope#{result => certificate(E), command => Command, definition => maps:get(definition, W)},
            Actions = case maps:is_key(not_before_unix_ms, Command) of true -> [schedule_retry, retry]; false -> [retry] end,
            {ok, [{Action, Context, Resource} || Action <- Actions]};
        _ -> denied
    end;
retry_permissions(_, _, _) -> {ok, []}.

retry_authority(P, #{retry_of := _}, Options) ->
    #{command := Command, context := Context} = maps:get(pending_retry, loom_workflow:metadata(P)),
    authority(retry, Options, Context, Command, P);
retry_authority(_, _, _) -> ok.

%% Due schedules use the same atomic retry transition, with the stored command
%% and fresh authority. Only the exact, still-pending schedule bypasses its old
%% reviewed revision; every eligibility check runs again against current state.
check_retry(P, Options, Command) -> check(retry, P, Options, Command).
authorize_retry(P, Options, Context, Command) -> authority(retry, Options, Context, Command, P).

schedule_pending(W, Options) ->
    case maps:get(retry_schedule, W, #{}) of
        #{status := scheduled, command := Command} -> not scheduled_due(W, Options, Command);
        _ -> false
    end.
scheduled_due(W, Options, Command) ->
    case maps:get(retry_schedule, W, #{}) of
        #{status := scheduled, command := Command, command_id := Id, not_before_unix_ms := Due} ->
            maps:get(due_retry_schedule, Options, undefined) =:= Id andalso
                loom_clock:now_ms() >= Due;
        _ -> false
    end.
schedule_started(W, Options) ->
    case maps:get(retry_schedule, W, #{}) of
        #{status := scheduled, command := Command} = Schedule ->
            case scheduled_due(W, Options, Command) of
                true -> W#{retry_schedule => Schedule#{status => started}};
                false -> W
            end;
        _ -> W
    end.

fire_schedule(Registry, Options, Context, Command) ->
    DueOptions = Options#{due_retry_schedule => maps:get(command_id, Command)},
    case prepare_schedule(DueOptions, Context, Command) of
        {ok, _} ->
            Manager = loom_services:resolve({loom_service, Registry, loom_project_sup_sup}),
            case loom_project_sup_sup:stop_project(Manager, maps:get(workflow_id, Command)) of
                ok -> case prepare_schedule(DueOptions, Context, Command) of
                    {ok, P} ->
                        {ok, Digest} = loom_protocol:digest(schedule_retry, Command),
                        case commit(retry, P, Digest, DueOptions, Context, Command) of
                            {ok, Next, Reply} ->
                                StartOptions = Options#{continuation_command => maps:get(command_id, Command)},
                                case loom_project_sup_sup:start_project(Manager, Next, [], StartOptions) of
                                    {ok, _} -> ok;
                                    _ -> loom_workflow:recover(Next, Options)
                                end,
                                {ok, Reply};
                            Error -> Error
                        end;
                    Error -> Error
                end;
                _ -> err(unavailable)
            end;
        Error -> Error
    end.
prepare_schedule(Options, Context, Command) ->
    case loom_workflow:lookup(Options, Context, maps:get(workflow_id, Command)) of
        {ok, P} ->
            case scheduled_due(loom_workflow:metadata(P), Options, Command) of
                false -> err(retry_schedule_not_pending);
                true -> case authority(retry, Options, Context, Command, P) of
                    ok -> case check(retry, P, Options, Command) of ok -> {ok, P}; Error -> Error end;
                    Error -> Error
                end
            end;
        Error -> Error
    end.
