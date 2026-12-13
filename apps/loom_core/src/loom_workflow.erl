%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Generic workflow data and projections, used by the existing project owner.
%% Lifecycle state and its ordered event are committed together.
-module(loom_workflow).
-include_lib("loom_store/include/loom_store.hrl").
-export([questions/2]).
-export([wake/1]).
-export([metadata/1, expires_at/1, id/3, windowed_id/5, build/3, tasks/1, step/2, envelope/3, output/1,
    save/5, save/6, sync/3, snapshot/2, summary/1, gate/3, prepare_command/5, recover/2,
    boundary/3, lookup/3, visible/2, error_result/1, terminal/1, attempt_evidence/1]).

metadata(#project{planning_context = Context}) -> maps:get(workflow, Context, undefined).
id(InstanceId, Scope, CommandId) ->
    <<"wf-", (binary:encode_hex(crypto:hash(sha256,
        term_to_binary({InstanceId, Scope, CommandId}, [deterministic])), lowercase))/binary>>.

%% A submission with `idempotency_window_ms` deduplicates its command ID only
%% for that long after its run was created. Its run ID adds the window-sized
%% time bucket it was created in; an unexpired run with the same command ID was
%% created in this bucket or the one before (loom_control checks both).
windowed_id(InstanceId, Scope, CommandId, Window, Bucket) ->
    <<"wf-", (binary:encode_hex(crypto:hash(sha256,
        term_to_binary({InstanceId, Scope, CommandId, {window, Window, Bucket}}, [deterministic])), lowercase))/binary>>.

build(Options, Context, Command) ->
    InstanceId = maps:get(instance_id, Options), Scope = maps:get(scope, Context),
    %% One instant for both the bucket and created_at.
    Now = loom_clock:now_ms(),
    Id = case maps:find(idempotency_window_ms, Command) of
        {ok, Window} -> windowed_id(InstanceId, Scope, maps:get(command_id, Command), Window,
            Now div Window);
        error -> id(InstanceId, Scope, maps:get(command_id, Command))
    end,
    SourceDefinition = maps:get(definition, Command),
    {Definition, LoopSteps} = loom_loop:expand(SourceDefinition),
    {ok, Digest0} = loom_protocol:digest(submission, Command),
    %% A rewind's identity includes where it starts, so the same command ID with
    %% another step is a conflict rather than the earlier run.
    {Digest, Rewind} = case maps:find(rewind, Options) of
        {ok, #{workflow_id := From, step_id := Step, reused := Reused, seed := Seed,
                journal := Journal, journal_from := JournalFrom} = Plan} ->
            %% Steps rerun with a corrected input are named where the run came from.
            Origin0 = case maps:get(corrected, Plan, []) of
                [] -> #{workflow_id => From, step_id => Step};
                Corrected -> #{workflow_id => From, step_id => Step, corrected_inputs => Corrected}
            end,
            %% A fork of a run that was still active says when it was made.
            Origin = maps:merge(Origin0, maps:with([forked_at_unix_ms], Plan)),
            {hash([Digest0, From, Step, atom_to_binary(Journal)]), #{rewound_from => Origin,
                rewind_reused => Reused, rewind_seed => Seed, rewind_journal => JournalFrom}};
        error -> {Digest0, #{}}
    end,
    TaskIds = maps:from_list([{maps:get(id, S), <<"task-", (hash([Id, maps:get(id, S)]))/binary>>}
        || S <- maps:get(steps, Definition)]),
    W = #{instance_id => InstanceId, context => Context, definition => Definition,
        loop_steps => LoopSteps, loop_version => 1,
        submission => Command, digest => Digest, revision => 0, statuses => #{}, commands => #{},
        approval_timing_version => 1, dependency_timing_version => 1,
        remote_recovery => maps:get(recovery, maps:get(remote, Options, #{}), explicit),
        restart_recovery => maps:get(restart_recovery, Options, automatic),
        task_ids => TaskIds, created_at => Now, event_history_limit => maps:get(event_history_limit, Options, undefined),
        resume_contract => loom_continuation:contract(Definition, Options),
        deadline => min(Now + maps:get(max_duration_ms, maps:get(limits, Definition)),
            maps:get(parent_deadline, Options, 9007199254740991))},
    #project{id = Id, requested_by = maps:get(id, maps:get(actor, Context)),
        created_at = Now div 1000, planning_context = #{workflow => maps:merge(maps:merge(maps:merge(W, Rewind),
            maps:with([traceparent, orchestrated_parent, orchestrated_step, orchestrated_entry, orchestrated_item,
                continued_from, handles_failure_of, compensates, replayed_from, schedule, called_by, started_by], Options)),
            loom_worker_build:pin(Options, Definition))}}.

hash(Value) ->
    {ok, Hash} = loom_protocol:digest(payload, #{schema_version => 1, value => Value}), Hash.

%% A rewound run's reused steps start with their recorded status and history.
tasks(Project) ->
    W = metadata(Project), Ids = maps:get(task_ids, W),
    loom_rewind:seed([#task{id = maps:get(maps:get(id, S), Ids), project_id = Project#project.id,
        title = maps:get(id, S), worker_type = maps:get(kind, S),
        dependencies = [maps:get(D, Ids) || D <- maps:get(dependencies, S)],
        retry_policy = #{max_attempts => 1, attempts => 0}, requested_by = Project#project.requested_by,
        priority = maps:get(priority, maps:get(submission, W), normal)}
        || S <- maps:get(steps, maps:get(definition, W))], maps:get(rewind_seed, W, #{})).

step(Project, TaskId) ->
    W = metadata(Project), Ids = maps:get(task_ids, W),
    hd([S || S <- maps:get(steps, maps:get(definition, W)), maps:get(maps:get(id, S), Ids) =:= TaskId]).

output(#task{execution_history = History}) ->
    case lists:reverse(History) of
        [#{operation_result := #{output := Output}} | _] -> Output;
        _ -> null
    end.

envelope(Project, Task, ExecutionId) ->
    W = metadata(Project), S = step(Project, Task#task.id),
    %% Inputs and dependency outputs are bound to this exact operation envelope.
    Envelope = #{schema_version => 1, instance_id => maps:get(instance_id, W),
        scope => maps:get(scope, maps:get(context, W)), workflow_id => Project#project.id,
        task_id => Task#task.id, attempt_id => ExecutionId, operation_id => ExecutionId,
        operation => maps:get(operation, S), operation_version => maps:get(operation_version, S),
        generation => 1, input_digest => binary:copy(<<"0">>, 64),
        deadline_unix_ms => maps:get(deadline, W), input => #{}, effect => read_only,
        max_output_bytes => maps:get(max_output_bytes, maps:get(limits, maps:get(definition, W)))},
    %% A scheduled run's code sees which slot it serves.
    case maps:find(schedule, W) of
        {ok, Slot} -> Envelope#{schedule => Slot};
        error -> Envelope
    end.

save(Project, Statuses, Options, Type, Data) -> save(Project, Statuses, Options, Type, Data, []).
save(Project, Statuses, Options, Type, Data, Writes) ->
    Store = loom_services:store(Options),
    Saved = loom_store:transaction(Store, fun() -> save_transaction(Project, Statuses, Options, Type, Data, Writes) end),
    %% A finished flow-controlled run frees its key's slot: release the queue now.
    case terminal(Project#project.status) andalso maps:is_key(flow, maps:get(definition, metadata(Project))) of
        true -> loom_flow:kick(Options);
        false -> ok
    end,
    wake(Project),
    Saved.

%% A run that stops, finishes or suspends wakes its own coordinator and the run
%% waiting on it (parent step or service caller), so their child polls see it
%% now. Saved inside an outer transaction, the hint can arrive before COMMIT:
%% a woken poll then retries shortly (loom_project_coordinator), and callers
%% that commit status changes themselves wake again afterwards.
wake(#project{id = Id, status = Status} = Project) ->
    case lists:member(Status, [completed, failed, cancelled, rejected, suspended, cancelling]) of
        true ->
            W = metadata(Project),
            Waiting = [P || P <- [maps:get(orchestrated_parent, W, none),
                maps:get(workflow_id, maps:get(called_by, W, #{}), none)], is_binary(P)],
            loom_remote_wake:runs_changed([Id | Waiting]);
        false -> ok
    end.

save_transaction(Project, Statuses, Options, Type, Data, Writes) ->
    W = metadata(Project), Revision = maps:get(revision, W) + 1,
    Now = loom_clock:now_ms(),
    Timed = case lists:member(Project#project.status, [completed, failed, cancelled, rejected, suspended]) of
        true -> W#{finished_at => maps:get(finished_at, W, Now)};
        false -> W
    end,
    Store = loom_services:store(Options),
    Expected = case loom_store:get(Store, projects, Project#project.id) of
        {error, not_found} when Type =:= workflow_submitted -> {error, not_found};
        {ok, Existing} ->
            case maps:is_key(recovery_settled,metadata(Existing)) of true->error({loom_lifecycle,recovery_settled});false->ok end,
            case maps:is_key(archive_digest,metadata(Existing)) of true->error({loom_lifecycle,archived});false->ok end,
            case maps:get(revision, metadata(Existing)) =:= maps:get(revision, W) of
                true -> {ok, Existing}; false -> error(stale_revision)
            end
    end,
    %% Compare persisted statuses, including continuation/recovery commits. Each wait
    %% boundary shares the exact commit and timestamp of its status transition.
    Previous = case Expected of {ok, Prior} -> metadata(Prior); _ -> #{} end,
    HoldTimed = case lists:member(Project#project.status, [completed, failed, cancelled, rejected]) of
        true -> maps:remove(admission_holds, Timed);
        false -> Timed
    end,
    AttentionTimed = case {Project#project.status, Expected} of
        {suspended, {ok, #project{status = suspended}}} -> HoldTimed;
        {suspended, _} -> HoldTimed#{suspended_at => Now};
        _ -> maps:remove(suspended_at, HoldTimed)
    end,
    SignalTimed = loom_signal:advance(AttentionTimed, Statuses, maps:get(definition, W), Now),
    WaitTimed = loom_approval_timing:advance(Previous, SignalTimed, Statuses, Now, Revision),
    DependencyTimed = loom_stall:signal_since(Previous,
        loom_wait_timing:advance(Previous, WaitTimed, Statuses, Now, Revision, dependency), Statuses, Now, Revision),
    Linked = lists:foldl(fun
        ({executions, #execution{status = queued, task_id = Task, id = Attempt}}, Acc) ->
            case maps:get(Task, Statuses, undefined) of
                ready -> loom_wait_timing:bind_attempt(Acc, Task, Attempt);
                _ -> Acc
            end;
        (_, Acc) -> Acc
    end, DependencyTimed, Writes),
    Retained = loom_event_history:advance(Store, Project#project.id, loom_wait_timing:retain(Linked), Revision),
    Updated0 = Project#project{planning_context = #{workflow => Retained#{revision => Revision,
        statuses => Statuses, updated_at => Now}}},
    ChildWrites = case {Type, Expected} of
        {workflow_submitted, {error, not_found}} ->
            case loom_lifecycle:admission(Store,Project) of ok->ok;{error,#{code:=QuotaError}}->error({loom_lifecycle,QuotaError}) end,
            ok = loom_children:check_submission(Project, Store),
            ok = loom_event_wait:watch_cancel(Store, Project),
            loom_child_runs:submission_writes(Options, Project);
        _ -> []
    end,
    %% Every settlement path, including reconciliation and restart, derives
    %% accounting from the stable-call ledger under the same writer lock.
    SettledWrites = [case Write of
        {executions, E} -> {executions, loom_call_usage:finalize(E, Store)};
        _ -> Write
    end || Write <- Writes],
    NotePrior = case Expected of {ok, PriorProject} -> PriorProject; _ -> none end,
    %% A run ending with undo work records its compensation in the same commit.
    {Updated, Compensation} = loom_saga:on_finish(NotePrior, Updated0, SettledWrites, Revision, Options),
    Notes = Compensation ++ loom_notify:derive(NotePrior, Updated, Statuses, Type, Revision, Options),
    %% A run on a build being ramped is counted toward its rollback rule.
    {RampWrites, RampNotes} = loom_worker_build:on_finish(Store, NotePrior, Updated, Options),
    ok = loom_store:commit(Store, [{projects, Project#project.id, Expected}],
        [{projects, Updated} | SettledWrites ++ ChildWrites ++ RampWrites ++ [{notifications, N} || N <- Notes]],
        [#event{project_id = Project#project.id, type = Type,
            payload = #{workflow_revision => Revision, data => Data}, at = Now}]),
    loom_notify:nudge(Options, Notes ++ RampNotes),
    %% Cancellation intent and its grace deadline share the lifecycle commit.
    %% A delayed scheduler must not expose cancelling + an unmarked live attempt
    %% to receipt observers and prematurely classify cooperative cleanup unknown.
    case {Project#project.status, Expected} of
        {cancelling, {ok, #project{status = PriorStatus}}} when PriorStatus =/= cancelling ->
            lists:foreach(fun
                (#execution{id = Attempt, status = running, result = #{remote_worker := _}}) ->
                    loom_remote:request_cancel(Options, Attempt);
                (_) -> ok
            end, loom_store:workflow_records(Store, executions, Project#project.id));
        _ -> ok
    end,
    Updated.

sync(Project, Statuses, Options) ->
    W = metadata(Project), Values = maps:values(Statuses),
    AllPresent = map_size(Statuses) =:= map_size(maps:get(task_ids, W)),
    AllSettled = AllPresent andalso lists:all(fun terminal/1, Values),
    Target = case lists:member(uncertain, Values) of
        true -> suspended;
        false -> stop_target(W, Values)
    end,
    sync_status(Project, Statuses, Options, W, AllSettled, Target).

stop_target(W, Values) ->
    case maps:get(stop_target, W, undefined) of
        undefined -> case {lists:member(failed, Values), lists:member(rejected, Values), lists:member(uncertain, Values)} of
            {true, _, _} -> failed;
            {_, true, _} -> rejected;
            {_, _, true} -> suspended;
            _ -> case lists:member(cancelled, Values) of true -> cancelled; false -> undefined end
        end;
        ExistingTarget -> ExistingTarget
    end.
sync_status(Project, Statuses, Options, W, AllSettled, Target) ->
    {Status, Stop} = case {Project#project.status, Target, AllSettled} of
        {active, undefined, true} -> {completed, false};
        {active, undefined, false} -> {active, false};
        {active, SettledTarget, true} -> {SettledTarget, false};
        {active, _, _} -> {cancelling, true};
        {cancelling, _, true} -> {Target, false};
        {Other, _, _} -> {Other, false}
    end,
    %% Only a run still stopping records where it stops: a suspended or finished
    %% run is already there, and a write would only move its revision on (a
    %% caller holding the suspended run's revision would then be refused).
    NextW = case {Target, Project#project.status} of
        {undefined, _} -> W;
        {_, S} when S =:= active; S =:= cancelling -> W#{stop_target => Target};
        _ -> W
    end,
    Next = Project#project{status = Status, planning_context = #{workflow => NextW}},
    case Next =:= Project andalso Statuses =:= maps:get(statuses, W) of
        true -> {Project, Stop};
        false -> {save(Next, Statuses, Options, workflow_updated, #{<<"status">> => atom_to_binary(Status)}), Stop}
    end.

terminal(completed) -> true;
terminal(failed) -> true;
terminal(cancelled) -> true;
terminal(rejected) -> true;
terminal(uncertain) -> true;
terminal(skipped) -> true;
terminal(_) -> false.

snapshot(Project, Options) ->
    W = metadata(Project), Definition = maps:get(definition, W),
    Statuses = maps:get(statuses, W), Ids = maps:get(task_ids, W), Store = loom_services:store(Options),
    OutputBudget = min(4096, 262144 div length(maps:get(steps, Definition))),
    LegacyExecutions = fun() -> loom_store:list_by(Store, executions,
        fun(E) -> E#execution.project_id =:= Project#project.id end) end,
    Executions = case Store of
        default -> LegacyExecutions();
        {loom_store_pg, _} -> loom_store:workflow_records(Store, executions, Project#project.id);
        _ -> case loom_store:workflow_executions(Store, [Project#project.id], 10000) of
            {ok, Records} -> Records;
            %% Preserve legacy oversized histories; normal admitted workflows
            %% have at most 1024 attempts. Never truncate retry/accounting evidence.
            {error, query_limit_exceeded} -> LegacyExecutions()
        end
    end,
    Tasks = [T || Id <- maps:values(Ids), {ok, T = #task{project_id = ProjectId}} <-
        [loom_store:get(Store, tasks, Id)], ProjectId =:= Project#project.id],
    TaskMap = maps:from_list([{T#task.id, T} || T <- Tasks]),
    Steps = [begin
        Id = maps:get(maps:get(id, S), Ids), Status = maps:get(Id, Statuses, waiting_dependencies),
        Attempts = lists:keysort(#execution.attempt, [E || E <- Executions, E#execution.task_id =:= Id]),
        Latest = lists:reverse(lists:sublist(lists:reverse(Attempts), 5)),
        Out = case {Status, maps:find(Id, TaskMap)} of
            {completed, {ok, T}} -> output(T);
            {uncertain, {ok, T}} -> output(T);
            {failed, {ok, T}} -> output(T);
            _ -> null
        end,
        Base0 = #{id => maps:get(id, S), task_id => Id, kind => maps:get(kind, S),
            dependencies => maps:get(dependencies, S), status => Status,
            attempt_count => length(Attempts), attempts => [attempt(E, OutputBudget) || E <- Latest]},
        Base1 = case maps:find(maps:get(id, S), maps:get(loop_steps, W, #{})) of
            {ok, Loop} -> Base0#{loop => Loop};
            error -> Base0
        end,
        %% A rewound run's reused step kept the original run's result.
        Base = case lists:member(maps:get(loop_id, maps:get(maps:get(id, S), maps:get(loop_steps, W, #{}), #{}), maps:get(id, S)),
                maps:get(rewind_reused, W, [])) of
            true -> Base1#{reused => true};
            false -> Base1
        end,
        Identified = case maps:get(kind, S) of
            gate -> Base#{gate_id => gate_id(Project, Id)};
            child -> Base#{child_workflow_id => maps:get(workflow_id,
                maps:get(Id, maps:get(children, W, #{}), #{}), null)};
            service -> Base#{service => maps:get(service, S), service_workflow_id => maps:get(workflow_id,
                maps:get(Id, maps:get(service_calls, W, #{}), #{}), null)};
            map -> Base#{child_workflow_ids => [I || #{workflow_id := I} <-
                maps:get(items, maps:get(Id, maps:get(children, W, #{}), #{}), [])]};
            wait -> Base#{signal_name => maps:get(signal_name, S), on_timeout => maps:get(on_timeout, S, fail),
                wait_deadline_unix_ms => case loom_signal:deadline(Project, Id) of 0 -> null; Due -> Due end};
            sleep -> Base#{duration_ms => maps:get(duration_ms, S),
                sleep_deadline_unix_ms => case loom_signal:deadline(Project, Id) of 0 -> null; Due -> Due end};
            _ -> Base
        end,
        Conditioned0 = case maps:find(run_if, S) of
            {ok, Condition} -> Identified#{run_if => Condition};
            error -> Identified
        end,
        %% A journaled operation paused in code shows what it is waiting for.
        Conditioned = case {maps:get(kind, S), Status, maps:find(Id, TaskMap)} of
            {operation, Paused, {ok, PausedTask}} when Paused =:= sleeping; Paused =:= waiting_signal;
                                                        Paused =:= waiting_children ->
                case [Y || #{yielded := Y = #{key := _}} <- PausedTask#task.execution_history] of
                    [] -> Conditioned0;
                    Ys ->
                        Yield = maps:with([kind, key, deadline_unix_ms, signal_name], lists:last(Ys)),
                        YieldDue = case loom_signal:yield_deadline(PausedTask) of 0 -> null; Ms -> Ms end,
                        Conditioned0#{yield => case maps:is_key(deadline_unix_ms, Yield) of
                            true -> Yield#{deadline_unix_ms => YieldDue};
                            false -> Yield
                        end}
                end;
            _ -> Conditioned0
        end,
        %% A step whose attempt waits for its shared rate limits says since when.
        Limited00 = case maps:find(Id, maps:get(rate_waits, W, #{})) of
            {ok, RateWait} -> Conditioned#{rate_limited => RateWait};
            error -> Conditioned
        end,
        %% Or for an open circuit breaker.
        Limited0 = case maps:find(Id, maps:get(circuit_waits, W, #{})) of
            {ok, CircuitWait} -> Limited00#{circuit_open => CircuitWait};
            error -> Limited00
        end,
        %% Or for room under the instance's limits (loom_admission_queue).
        Limited1 = case maps:find(Id, maps:get(capacity_waits, W, #{})) of
            {ok, CapacityWait} when Status =:= ready -> Limited0#{waiting_for_capacity => CapacityWait};
            _ -> Limited0
        end,
        %% A step completed from the cross-run cache names the run it came from.
        Limited = case maps:find(Id, TaskMap) of
            {ok, #task{execution_history = History}} ->
                case [C || #{cache_hit := C} <- History] of
                    [] -> Limited1;
                    Hits -> Limited1#{cached_from => maps:with([workflow_id, step_id], lists:last(Hits))}
                end;
            error -> Limited1
        end,
        Projected = maps:merge(maps:merge(Limited, loom_progress_guard:step_projection(Project, S, Attempts, Store)), project_value(output, Out, OutputBudget)),
        case Status of
            waiting_gate ->
                G = gate(Project, Id, Options),
                Projected#{gate => maps:merge(G, project_value(candidate, maps:get(candidate, G), OutputBudget))};
            _ -> Projected
        end
    end || S <- maps:get(steps, Definition)],
    {ok, DefinitionDigest} = loom_protocol:digest(definition,
        maps:get(definition, maps:get(submission, W, #{}), Definition)),
    (summary(Project))#{definition_digest => DefinitionDigest, steps => Steps, continuation => loom_continuation:projection(Project, Options, Executions, Tasks),
        admission_hold => loom_admission_hold:projection(Project, Options, Executions),
        metadata => loom_run_metadata:get(Options, Project#project.id),
        questions => questions(Project, Options),
        scores => loom_score:projection(loom_services:store(Options), Project#project.id),
        event_history => loom_event_history:projection(W)}.

%% When a run still held before its start expires (submission `ttl_ms`), or null.
expires_at(Project) ->
    W = metadata(Project),
    case maps:find(ttl_ms, maps:get(submission, W)) of
        %% A delayed run's TTL counts from its start time.
        {ok, Ttl} -> max(maps:get(created_at, W), maps:get(start_at_unix_ms, W, 0)) + Ttl;
        error -> null
    end.

summary(Project) ->
    W = metadata(Project), Definition = maps:get(definition, W),
    Status = case {Project#project.status, maps:is_key(pause, W)} of
        {active, true} -> paused;
        _ -> case Project#project.status =:= active andalso lists:member(waiting_gate, maps:values(maps:get(statuses, W))) of
            true -> waiting_for_approval;
            false -> case Project#project.status of active -> running; Other -> Other end
        end
    end,
    #{schema_version => 1, instance_id => maps:get(instance_id, W),
        scope => maps:get(scope, maps:get(context, W)), workflow_id => Project#project.id,
        host_run_id => maps:get(host_run_id, maps:get(submission, W)), name => maps:get(name, Definition),
        session => maps:get(session, maps:get(submission, W), null),
        tags => maps:get(tags, maps:get(submission, W), []),
        worker_build => maps:get(worker_build, W, null),
        expires_at_unix_ms => expires_at(Project),
        %% A delayed submission's start time (loom_delay), or null.
        start_at_unix_ms => maps:get(start_at_unix_ms, W, null),
        %% When the command ID stops deduplicating (`idempotency_window_ms`), or null.
        idempotency_expires_at_unix_ms => case maps:find(idempotency_window_ms, maps:get(submission, W)) of
            {ok, Window} -> maps:get(created_at, W) + Window;
            error -> null
        end,
        expired => maps:get(status, maps:get(hold, W, #{}), null) =:= expired,
        continued_from => maps:get(continued_from, W, null),
        handles_failure_of => maps:get(handles_failure_of, W, null),
        compensates => maps:get(compensates, W, null),
        compensation => maps:get(compensation, W, null),
        pause => maps:get(pause, W, null),
        breakpoints => loom_breakpoint:current(W),
        replayed_from => maps:get(replayed_from, W, null),
        rewound_from => maps:get(rewound_from, W, null),
        schedule => maps:get(schedule, W, null),
        called_by => maps:get(called_by, W, null),
        started_by => maps:get(started_by, W, null),
        definition_version => maps:get(definition_version, Definition), policy_version => maps:get(policy_version, Definition),
        revision => maps:get(revision, W), status => Status,
        created_at_unix_ms => maps:get(created_at, W), deadline_unix_ms => maps:get(deadline, W),
        updated_at_unix_ms => maps:get(updated_at, W, maps:get(created_at, W)),
        finished_at_unix_ms => maps:get(finished_at, W, null),
        duration_ms => case {Project#project.status, maps:find(finished_at, W)} of
            {_, {ok, Finished}} -> max(0, Finished - maps:get(created_at, W));
            {active, error} -> max(0, loom_clock:now_ms() - maps:get(created_at, W));
            {cancelling, error} -> max(0, loom_clock:now_ms() - maps:get(created_at, W));
            _ -> null
        end}.

gate_id(Project, TaskId) -> <<"gate-", (hash([Project#project.id, TaskId]))/binary>>.

gate(Project, TaskId, Options) ->
    W = metadata(Project), S = step(Project, TaskId), Definition = maps:get(definition, W),
    Store = loom_services:store(Options), Ids = maps:get(task_ids, W),
    Candidate = maps:from_list([{Dependency, output(T)} || Dependency <- maps:get(dependencies, S),
        {ok, T} <- [loom_store:get(Store, tasks, maps:get(Dependency, Ids))]]),
    Evidence = #{<<"workflow_id">> => Project#project.id, <<"step_id">> => maps:get(id, S),
        <<"definition_version">> => maps:get(definition_version, Definition), <<"policy">> => maps:get(policy, S)},
    case loom_protocol:digest(payload, #{schema_version => 1, value => Candidate}) of
        {ok, CandidateDigest} ->
            #{gate_id => gate_id(Project, TaskId),
                policy => maps:get(policy, S), policy_version => maps:get(policy_version, Definition),
                candidate_digest => CandidateDigest, evidence_digest => hash(Evidence), candidate => Candidate, evidence => Evidence};
        Error -> Error
    end.

prepare_command(Type, Project, Context, Command, Options) ->
    W = metadata(Project),
    case maps:get(scope, Context) =:= maps:get(scope, maps:get(context, W)) of
        true -> case maps:is_key(archive_digest,W) of
            true -> error_result(archived);
            false -> prepare_authorized(Type, Project, Context, Command, Options)
        end;
        false -> error_result(not_found)
    end.
prepare_authorized(Type, Project, Context, Command, Options) ->
    W = metadata(Project),
    case loom_authorization:check(Options, Type, Context, #{workflow_id => Project#project.id, command => Command}) of
        ok ->
            Digest = command_digest(Type, Command),
            Key = maps:get(command_id, Command),
            case maps:find(Key, maps:get(commands, W)) of
                {ok, #{digest := Digest, reply := Reply}} -> {ok, Reply, Project, replay};
                {ok, _} -> error_result(idempotency_conflict);
                error -> prepare_fresh(Type, Project, Command, Digest, Options)
            end;
        Error -> Error
    end.

%% An internal delivery (loom_control:deliver/5) has no revision: repeated, it is
%% the same command whatever happened to the run since.
command_digest(Type, Command) when Type =:= signal, not is_map_key(expected_revision, Command);
        Type =:= cancel, not is_map_key(expected_revision, Command) ->
    {ok, Digest} = loom_protocol:digest(Type, (maps:without([wait_key, wait_ms], Command))#{expected_revision => 0}),
    Digest;
%% How long a signal may be held is not part of what it says.
command_digest(signal, Command) ->
    {ok, Digest} = loom_protocol:digest(signal, maps:remove(wait_ms, Command)),
    Digest;
command_digest(Type, Command) ->
    {ok, Digest} = loom_protocol:digest(Type, Command),
    Digest.

%% A signal tells its sender whether to try again: a run that is not active
%% (`workflow_not_active`, also when the revision read is stale) or a wait that is
%% over (`wait_closed`, loom_signal) never takes it, and every refusal carries the
%% run's status and revision and the step's status. With `wait_ms` it may act on a
%% later revision than its sender read (loom_signal:holdable/3).
prepare_fresh(signal, Project, Command, Digest, Options) ->
    W = metadata(Project),
    Result = case Project#project.status of
        active ->
            Current = maps:get(expected_revision, Command, maps:get(revision, W)) =:= maps:get(revision, W),
            case Current orelse (maps:get(wait_ms, Command, 0) > 0 andalso loom_signal:holdable(Project, Command, Options)) of
                true -> accepted(signal, Project, Command, Digest, Options);
                false -> error_result(stale_revision)
            end;
        _ -> error_result(workflow_not_active)
    end,
    loom_signal:refusal(Project, Command, Result);
prepare_fresh(Type, Project, Command, Digest, Options) ->
    W = metadata(Project),
    MayCancelHold = Type =:= cancel andalso (Project#project.status =:= held orelse
        (Project#project.status =:= suspended andalso
        loom_admission_hold:cancellable(Project, loom_store:workflow_records(loom_services:store(Options), executions, Project#project.id), Options))),
    %% Pause and unpause may omit the revision: an operator stopping an agent
    %% should not race the run's own progress. So do Loom's own deliveries; a
    %% caller's signal or cancel always has one (its schema requires it).
    Expected = case lists:member(Type, [pause, unpause, resolve_step, reschedule_timer, set_breakpoints, answer,
            signal, cancel]) of
        true -> maps:get(expected_revision, Command, maps:get(revision, W));
        false -> maps:get(expected_revision, Command)
    end,
    MayResolve = Type =:= resolve_step andalso lists:member(Project#project.status,
        [suspended, completed, failed, cancelled, rejected]),
    case {Expected =:= maps:get(revision, W), Project#project.status =:= active orelse MayCancelHold orelse MayResolve} of
        {false, _} -> error_result(stale_revision);
        {true, true} -> accepted(Type, Project, Command, Digest, Options);
        %% A suspended run is cancelled once every effect is settled: say what
        %% blocks it (inspect, resolve or retry the attempt), not that it ended.
        _ when Type =:= cancel, Project#project.status =:= suspended -> error_result(incomplete_operation);
        _ -> error_result(workflow_not_active)
    end.

accepted(Type, Project, Command, Digest, Options) ->
    W = metadata(Project),
    case command_action(Type, Project, Command, Options) of
        {ok, Action} ->
            Reply = #{schema_version => 1, workflow_id => Project#project.id, command_id => maps:get(command_id, Command), accepted => true},
            Commands = (maps:get(commands, W))#{maps:get(command_id, Command) => #{digest => Digest, reply => Reply}},
            {ok, Reply, Project#project{planning_context = #{workflow => W#{commands => Commands}}}, Action};
        Error -> Error
    end.

command_action(signal, Project, Command, Options) -> loom_signal:action(Project, Command, Options);
command_action(cancel, #project{status = suspended}, _, _) -> {ok, cancel_admission};
command_action(cancel, #project{status = held}, _, _) -> {ok, cancel_held};
command_action(cancel, _, _, _) -> {ok, stop};
command_action(pause, Project, _, _) ->
    case maps:is_key(pause, metadata(Project)) of true -> error_result(run_paused); false -> {ok, pause} end;
%% An answer goes to a step waiting on a question it asked, if it satisfies the
%% question's schema, as that step's answer signal.
command_action(answer, Project, #{step_id := StepId} = Command, Options) ->
    W = metadata(Project), Store = loom_services:store(Options),
    case maps:find(StepId, maps:get(task_ids, W)) of
        error -> error_result(unknown_step);
        {ok, TaskId} ->
            Answer = maps:get(answer, Command),
            Limit = maps:get(max_output_bytes, maps:get(limits, maps:get(definition, W))),
            case question(Store, TaskId) of
                {ok, #{key := Key, deadline_unix_ms := Deadline} = Q} ->
                    Schema = maps:get(answer_schema, Q, null),
                    case {maps:get(key, Command, Key) =:= Key, loom_clock:now_ms() < Deadline,
                          Schema =:= null orelse loom_input_schema:check(Schema, Answer) =:= ok,
                          iolist_size(json:encode(Answer)) =< Limit} of
                        {false, _, _, _} -> error_result(question_not_waiting);
                        {_, false, _, _} -> error_result(wait_expired);
                        {_, _, false, _} -> error_result(answer_schema_mismatch);
                        {_, _, _, false} -> error_result(output_limit_exceeded);
                        _ -> {ok, {signal, TaskId, Answer}}
                    end;
                none -> error_result(question_not_waiting)
            end
    end;
%% In a suspended run, a step whose latest attempt is uncertain and that nothing
%% could settle (a remote worker gone for good, an effect no inspection can
%% see): an operator states what happened, completed or failed, and answers for it.
command_action(resolve_step, Project = #project{status = suspended}, #{step_id := StepId} = Command, Options) ->
    W = metadata(Project), Store = loom_services:store(Options),
    case maps:find(StepId, maps:get(task_ids, W)) of
        error -> error_result(unknown_step);
        {ok, TaskId} ->
            Output = maps:get(output, Command, null), Outcome = maps:get(outcome, Command),
            Limit = maps:get(max_output_bytes, maps:get(limits, maps:get(definition, W))),
            Attempts = lists:reverse(lists:keysort(#execution.attempt, [E || E <- loom_store:workflow_records(Store,
                executions, Project#project.id), E#execution.task_id =:= TaskId])),
            case {maps:get(TaskId, maps:get(statuses, W), undefined), Attempts,
                    lists:member(Outcome, [completed, failed]), iolist_size(json:encode(Output)) =< Limit} of
                {_, _, _, false} -> error_result(output_limit_exceeded);
                {uncertain, [#execution{status = uncertain, id = Id, result = R} | _], true, true} ->
                    case maps:get(status, maps:get(reconciliation, R, #{}), not_checked) of
                        checking -> error_result(reconciliation_in_progress);
                        _ -> {ok, {resolve_uncertain, TaskId, Id, Outcome, Output}}
                    end;
                _ -> error_result(step_not_resolvable)
            end
    end;
%% After the run ended, an uncertain attempt of the step still holds its
%% outstanding-operation slot, and nothing inspected it or nothing can: the
%% operator states its outcome for that attempt alone (the latest uncertain
%% one). The run and its steps stay as they ended.
command_action(resolve_step, Project = #project{status = Status}, #{step_id := StepId} = Command, Options)
        when Status =:= completed; Status =:= failed; Status =:= cancelled; Status =:= rejected ->
    W = metadata(Project), Store = loom_services:store(Options),
    case maps:find(StepId, maps:get(task_ids, W)) of
        error -> error_result(unknown_step);
        {ok, TaskId} ->
            Output = maps:get(output, Command, null), Outcome = maps:get(outcome, Command),
            Limit = maps:get(max_output_bytes, maps:get(limits, maps:get(definition, W))),
            Uncertain = lists:reverse(lists:keysort(#execution.attempt, [E || E <- loom_store:workflow_records(Store,
                executions, Project#project.id), E#execution.task_id =:= TaskId, E#execution.status =:= uncertain])),
            case {Uncertain, lists:member(Outcome, [completed, failed]), iolist_size(json:encode(Output)) =< Limit} of
                %% Nothing is left unsettled: the run has simply ended.
                {[], _, _} -> error_result(workflow_not_active);
                {_, _, false} -> error_result(output_limit_exceeded);
                {[#execution{id = Id, result = R} | _], true, true} ->
                    case maps:get(status, maps:get(reconciliation, R, #{}), not_checked) of
                        checking -> error_result(reconciliation_in_progress);
                        _ -> {ok, {resolve_uncertain, TaskId, Id, Outcome, Output}}
                    end;
                _ -> error_result(step_not_resolvable)
            end
    end;
%% A step waiting with no attempt running: a signal wait, a sleep, a join, or a
%% journaled step that yielded at one of them.
command_action(resolve_step, _, #{outcome := failed}, _) -> error_result(step_not_resolvable);
command_action(resolve_step, Project, #{step_id := StepId} = Command, _) ->
    W = metadata(Project),
    case maps:find(StepId, maps:get(task_ids, W)) of
        error -> error_result(unknown_step);
        {ok, TaskId} ->
            Output = maps:get(output, Command, null),
            Limit = maps:get(max_output_bytes, maps:get(limits, maps:get(definition, W))),
            case {lists:member(maps:get(TaskId, maps:get(statuses, W), waiting_dependencies),
                    [waiting_signal, sleeping, waiting_children]),
                  iolist_size(json:encode(Output)) =< Limit} of
                {false, _} -> error_result(step_not_resolvable);
                {_, false} -> error_result(output_limit_exceeded);
                {true, true} -> {ok, {resolve, TaskId, maps:get(outcome, Command), Output}}
            end
    end;
%% A step whose timer is running: a sleep (or a journaled step yielded at a sleep,
%% a rate limit, a circuit breaker or a retry backoff) or a wait with a timeout
%% (a wait step, or a journaled wait, question, receive or event wait). The new
%% time is clamped to between now and the run's deadline.
command_action(reschedule_timer, Project, #{step_id := StepId} = Command, _) ->
    W = metadata(Project),
    case maps:find(StepId, maps:get(task_ids, W)) of
        error -> error_result(unknown_step);
        {ok, TaskId} ->
            Now = loom_clock:now_ms(),
            Wanted = case Command of
                #{wake_at_unix_ms := At} -> At;
                #{delay_ms := Delay} -> Now + Delay
            end,
            case maps:get(TaskId, maps:get(statuses, W), waiting_dependencies) of
                Status when Status =:= sleeping; Status =:= waiting_signal ->
                    {ok, {reschedule, TaskId, max(Now, min(Wanted, maps:get(deadline, W)))}};
                _ -> error_result(step_not_waiting)
            end
    end;
command_action(set_breakpoints, Project, #{breakpoints := Bs}, _) ->
    case loom_breakpoint:set(Project, Bs) of
        {ok, List} -> {ok, {breakpoints, List}};
        Error -> Error
    end;
command_action(unpause, Project, _, _) ->
    case maps:is_key(pause, metadata(Project)) of true -> {ok, unpause}; false -> error_result(run_not_paused) end;
command_action(gate_decision, Project, Command, Options) ->
    W = metadata(Project),
    Candidates = [{Id, gate(Project, Id, Options)} || {Id, waiting_gate} <- maps:to_list(maps:get(statuses, W))],
    Matches = [{Id, G} || {Id, G} <- Candidates, maps:get(gate_id, G) =:= maps:get(gate_id, Command)],
    case Matches of
        [{Id, G}] ->
            Keys = [gate_id, candidate_digest, evidence_digest, policy_version],
            case maps:with(Keys, Command) =:= maps:with(Keys, G) of
                true -> {ok, {gate, Id, maps:get(decision, Command)}};
                false -> error_result(stale_gate)
            end;
        _ -> error_result(gate_not_waiting)
    end.

recover(Project, Options) ->
    loom_store:transaction(loom_services:store(Options), fun() -> recover_transaction(Project, Options) end).
recover_transaction(Project, Options) ->
    W = metadata(Project), Store = loom_services:store(Options),
    case lists:member(Project#project.status, [completed, failed, cancelled, rejected, suspended]) of
        true -> {Project, [], none};
        false ->
            Executions = [E || E <- loom_store:workflow_records(Store, executions, Project#project.id),
                lists:member(E#execution.status, [queued, running])],
            Stored = loom_store:workflow_records(Store, tasks, Project#project.id),
            Resumed = [case terminal(T#task.status) of true -> T; false -> T#task{status = uncertain} end || T <- Stored],
            Statuses = maps:from_list([{T#task.id, T#task.status} || T <- Resumed]),
            Interrupted = case maps:find(continuation, W) of
                {ok, C} -> W#{continuation => C#{status => interrupted}};
                error -> W
            end,
            Recovered = loom_retry_schedule:interrupted(Interrupted),
            Halted = Project#project{status = suspended, planning_context = #{workflow => Recovered}},
            {save(Halted, Statuses, Options, workflow_suspended, #{<<"reason">> => <<"restart_requires_reconciliation">>},
                [{tasks, T} || T <- Resumed] ++ [{executions, interrupted(E)} || E <- Executions]),
                [{resume, T} || T <- Resumed], none}
    end.

%% A running attempt may have reached its operation, so its outcome is unknown.
%% A queued one never did: the scheduler records the intent and marks an attempt
%% running before it invokes anything. It is cancelled, so nothing asks an
%% operator to reconcile an attempt that was never sent.
interrupted(E = #execution{status = queued}) ->
    Now = loom_clock:now_ms(),
    E#execution{status = cancelled, finished_at = Now, heartbeat_at = Now};
%% A remote attempt no worker started cannot have run either (loom_remote).
interrupted(E = #execution{result = #{remote_worker := _}}) ->
    case loom_remote:stop_unstarted(E) of
        {ok, Stopped} -> Stopped;
        false -> E#execution{status = uncertain}
    end;
interrupted(E) -> E#execution{status = uncertain}.

boundary(Type, Context, Command) ->
    case {loom_protocol:validate(context, Context), loom_protocol:validate(Type, Command)} of
        {{ok, _}, {ok, _}} -> ok;
        {{error, _} = E, _} -> E;
        {_, E} -> E
    end.
lookup(Options, Context, Id) ->
    case loom_store:get(loom_services:store(Options), projects, Id) of
        {ok, P} -> visible(P, Context);
        _ -> error_result(not_found)
    end.
%% A stored run as the caller may see it: in the caller's scope and not archived.
visible(P, Context) ->
    case metadata(P) of
        #{context := #{scope := Scope}} ->
            case Scope =:= maps:get(scope, Context) of
                true -> case maps:is_key(archive_digest,metadata(P)) of true->error_result(archived);false->{ok,P} end;
                false -> error_result(not_found) end;
        _ -> error_result(not_found)
    end.
error_result(Code) -> {error, #{schema_version => 1, code => Code}}.

%% Keep status queries usable even when several individually valid outputs would
%% exceed a response. Retrieval of full omitted values belongs to the artifact API.
project_value(Key, Value, Budget) ->
    case iolist_size(json:encode(Value)) =< Budget of
        true -> #{Key => Value};
        false ->
            {Omitted, Digest} = case Key of input -> {input_omitted, input_digest}; output -> {output_omitted, output_digest}; candidate -> {candidate_omitted, candidate_digest} end,
            #{Key => null, Omitted => true, Digest => hash(Value)}
    end.

attempt(E, Budget) ->
    Log = case E#execution.output of B when is_binary(B) -> B; _ -> <<>> end,
    Size = min(byte_size(Log), min(Budget, 1024)),
    Fragment = binary:part(Log, byte_size(Log) - Size, Size),
    Safe = case unicode:characters_to_binary(Fragment, utf8, utf8) of
        B0 when is_binary(B0) -> B0; _ -> <<"Log text unavailable">>
    end,
    #{attempt_id => E#execution.id, number => E#execution.attempt, status => E#execution.status,
        retry => loom_continuation:attempt_retry(E), repair => loom_progress_guard:attempt_projection(E),
        reconciliation => loom_reconciler:projection(E), submission => loom_operation:submission(E),
        remote_worker => loom_remote:projection(E),
        capacity => loom_operation_capacity:projection(E), budget => loom_budget:projection(E),
        queued_at_unix_ms => nullable(E#execution.queued_at), started_at_unix_ms => nullable(E#execution.started_at),
        finished_at_unix_ms => nullable(E#execution.finished_at), duration_ms => nullable(E#execution.duration_ms),
        log_excerpt => Safe, log_truncated => byte_size(Log) > Size}.
nullable(undefined) -> null;
nullable(Value) -> Value.

%% Evidence is read separately from workflow snapshots. Only the public values
%% are projected: never expose worker options, authority or completion receipts.
attempt_evidence(E) ->
    Intent = maps:get(intent, E#execution.result, #{}),
    Result = maps:get(operation_result, E#execution.result, #{}),
    Log = case E#execution.output of B when is_binary(B) -> B; _ -> <<>> end,
    Size = min(byte_size(Log), 16384),
    Fragment = binary:part(Log, byte_size(Log) - Size, Size),
    Safe = utf8_tail(Fragment, byte_size(Log) > Size, 3),
    Base = (attempt(E, 1024))#{schema_version => 1,
        workflow_id => E#execution.project_id, task_id => E#execution.task_id,
        input_available => maps:is_key(input, Intent), output_available => maps:is_key(output, Result),
        operation => maps:get(operation, Intent, null),
        operation_version => maps:get(operation_version, Intent, null),
        effect => maps:get(effect, Intent, null),
        input_digest => maps:get(input_digest, Intent, null),
        log_excerpt => Safe, log_captured_bytes => byte_size(Log),
        log_excerpt_bytes => case Safe of null -> 0; _ -> byte_size(Safe) end,
        log_truncated => byte_size(Log) > Size,
        log_text_available => Safe =/= null, log_redaction => unknown},
    maps:merge(maps:merge(Base, project_value(input, maps:get(input, Intent, null), 16384)),
        project_value(output, maps:get(output, Result, null), 16384)).

%% A byte-bounded tail may begin inside a code point. Drop only the partial
%% leading character; invalid text elsewhere stays explicitly unavailable.
utf8_tail(Bytes, Trim, Left) ->
    case unicode:characters_to_binary(Bytes, utf8, utf8) of
        Valid when is_binary(Valid) -> Valid;
        {error, <<>>, <<Byte, Rest/binary>>} when Trim, Left > 0, Byte >= 128, Byte < 192 ->
            utf8_tail(Rest, Trim, Left - 1);
        _ -> null
    end.

%% The open question of a step waiting for an answer, or none.
question(Store, TaskId) ->
    case loom_store:get(Store, tasks, TaskId) of
        {ok, T = #task{status = waiting_signal, worker_type = operation}} ->
            case loom_journal:waiting_entry(Store, T) of
                #journal_entry{data = #{signal_name := <<"loom:answer">>, key := Key} = D} ->
                    {ok, (maps:with([question, answer_schema, deadline_unix_ms], D))#{key => Key,
                        asked_at_unix_ms => maps:get(began_at_unix_ms, D)}};
                _ -> none
            end;
        _ -> none
    end.

%% A run's open questions, for its projection.
questions(Project, Options) ->
    W = metadata(Project), Store = loom_services:store(Options),
    lists:sort([Q#{step_id => StepId} || {StepId, TaskId} <- maps:to_list(maps:get(task_ids, W)),
        maps:get(TaskId, maps:get(statuses, W, #{}), none) =:= waiting_signal,
        {ok, Q} <- [question(Store, TaskId)]]).
