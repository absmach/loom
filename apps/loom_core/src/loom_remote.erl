%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Durable remote-worker mailbox. Never reassign an uncertain execution.
-module(loom_remote).
-include_lib("loom_store/include/loom_store.hrl").
-export([rank/1, placement/5]).
-export([request/4, initialize/2, await/2, inspect/2, report/2, request_cancel/2, merge/2, projection/1, discover/3, admit/4, max_outstanding/2, nested/1, mark/2, observable/3, unstarted_cancellation/1, park/2, unpark/2, hold/2, stop_unstarted/1]).
initialize(#{dispatch := remote}, R) -> R#{remote_worker => #{state => queued, cancel_requested => false}};
initialize(_, R) -> R.
request(Instance, Action, Context, Command) ->
    case valid(Action, Context, Command) of
        false -> err(invalid_request);
        true ->
            O = loom_instance:options(Instance),
            %% An injected partition (loom_fault) cuts every worker off.
            case loom_fault:partitioned(O) of
                true -> err(unavailable);
                false -> request(O, Action, Context, Command, unpartitioned)
            end
    end.
request(O, Action, Context, Command, unpartitioned) ->
            case Action of
                discover -> discover_waiting(O, Context, Command);
                pending -> pending(O, Context, Command);
                _ ->
                    Result = loom_store:authorized_transaction(loom_services:store(O),
                        fun() -> lookup(O, Context, Command, Action) end,
                        fun(Snapshot) -> authorize(Action, O, Context, Command, Snapshot) end,
                        fun({ok, P, E, _}) -> update(Action, O, Context, Command, P, E) end),
                    %% A journaled spawn submits its child only after the mailbox
                    %% transaction, because submission runs host authorization.
                    loom_remote_wake:changed(maps:get(attempt_id, Command)),
                    case Result of
                        {journal_submit, Intent, Pending} -> loom_journal:finish_begin(O, Intent, Pending);
                        Other -> Other
                    end
            end.
%% A run's attempts this worker may claim now: like discovery, only those its
%% labels, instance and build place it to run (claim refuses the others with
%% placement_mismatch).
pending(O, C, Cmd) ->
    Id = maps:get(workflow_id, Cmd),
    case loom_workflow:lookup(O, C, Id) of
        {ok, P} -> case loom_authorization:check(O, worker_pending, C, #{workflow_id => Id}) of
            ok ->
                Rows = loom_store:workflow_records(loom_services:store(O), executions, Id),
                Actor = maps:get(id, maps:get(actor, C)),
                Items = [#{attempt_id => E#execution.id, operation => maps:get(operation, I),
                    operation_version => maps:get(operation_version, I)} ||
                    E = #execution{status = running, result = #{intent := I, remote_worker := #{state := queued}}} <- Rows,
                    P#project.status =:= active, now_ms() < maps:get(deadline_unix_ms, I),
                    placed(O, P, E, Cmd, Actor)],
                {ok, #{schema_version => 1, workflow_id => Id, attempts => Items}};
            Error -> Error end;
        Error -> Error
    end.
lookup(O, C, Cmd, Action) ->
    case loom_workflow:lookup(O, C, maps:get(workflow_id, Cmd)) of
        {ok, P} -> case loom_store:get(loom_services:store(O), executions, maps:get(attempt_id, Cmd)) of
            {ok, E = #execution{project_id = Id, result = #{remote_worker := _, intent := _}}} when Id =:= P#project.id ->
                Permissions = case lists:member(Action, [claim, start, heartbeat, journal_begin, runtime_prepare, runtime_bound, runtime_status]) of
                    true -> loom_operation:permission_snapshot(P, O, maps:get(context, loom_workflow:metadata(P)), maps:get(intent, E#execution.result));
                    false -> {ok, []}
                end,
                {ok, P, E, Permissions};
            _ -> err(not_found) end;
        Error -> Error
    end.
authorize(_, _, _, _, {error, _} = Error) -> Error;
authorize(A, O, C, Cmd, {ok, _P, E, Permissions}) ->
    I = maps:get(intent, E#execution.result),
    case loom_authorization:check(O, action(A), C, I#{command => Cmd}) of
        %% The run owner's current authority is re-checked before anything new
        %% can happen: a claim, a start, a lease renewal or a journaled call. A
        %% commit still records what an already started call returned.
        ok when A =:= claim; A =:= start; A =:= heartbeat; A =:= journal_begin;
                A =:= runtime_prepare; A =:= runtime_bound; A =:= runtime_status ->
            case loom_operation:authorize_permissions(Permissions, O) of
                ok -> ok;
                _ -> err(forbidden)
            end;
        Other -> Other
    end.
action(claim) -> worker_claim;
action(start) -> worker_start;
action(heartbeat) -> worker_heartbeat;
action(complete) -> worker_complete;
action(stream_emit) -> worker_stream;
action(metadata) -> worker_stream;
action(journal_begin) -> worker_journal;
action(journal_commit) -> worker_journal;
action(status) -> worker_status;
action(runtime_prepare) -> runtime_prepare;
action(runtime_bound) -> runtime_bound;
action(runtime_stopped) -> runtime_stopped;
action(runtime_status) -> runtime_status.
update(A, _, _, _, _, #execution{result=#{recovery_settled:=_}}) when A=/=status,A=/=runtime_status -> err(recovery_settled);
update(A, O, C, Cmd, P, E) ->
    R = maps:get(remote_worker, E#execution.result),
    Actor = maps:get(id, maps:get(actor, C)), Claim = maps:get(claim_id, Cmd),
    Owned = maps:get(worker_id, R, none) =:= Actor andalso maps:get(claim_id, R, none) =:= Claim,
    case {A, maps:get(state, R), Owned} of
        %% A paused run offers nothing (park/2).
        {claim, paused, _} -> err(run_paused);
        {claim, queued, _} -> case live(P, E, R) andalso placed(O, P, E, Cmd, Actor) of
            false -> case live(P, E, R) of true -> err(placement_mismatch); false -> err(lease_expired) end;
            true -> case loom_pool:claim(O,E) of
                ok ->
                Expiry = expiry(O, E),
                Reply = #{schema_version => 1, claim_id => Claim, lease_until_unix_ms => Expiry,
                    lease_ms => lease_ms(O, E), envelope => maps:get(intent, E#execution.result)},
                save(O, E, R#{pool_granted => loom_pool:name(E) =/= null, state => claimed, worker_id => Actor,
                    worker_instance => instance(Cmd, Actor), worker_build => maps:get(build_id, Cmd, null), claim_id => Claim, lease_until => Expiry, sequence => 0, claim_reply => Reply}), {ok, Reply};
                Wait -> Wait end
            end;
        {claim, _, true} -> {ok, maps:get(claim_reply, R)};
        {_, _, false} -> err(claim_conflict);
        {status, _, true} -> {ok, (projection(E))#{schema_version => 1}};
        {start, _, true} -> start(O, P, E, R);
        {heartbeat, _, true} -> heartbeat(O, Cmd, P, E, R);
        {complete, _, true} -> complete(O, Cmd, P, E, R);
        {stream_emit, _, true} ->
            case live(P, E, R) andalso maps:get(state, R) =:= started of
                true -> loom_stream:append(O, maps:get(intent, E#execution.result), maps:with([channel, data], Cmd));
                false -> err(lease_expired)
            end;
        {metadata, _, true} ->
            case live(P, E, R) andalso maps:get(state, R) =:= started of
                true -> loom_run_metadata:apply_ops(O, P#project.id, maps:get(updates, Cmd));
                false -> err(lease_expired)
            end;
        {Journal, _, true} when Journal =:= journal_begin; Journal =:= journal_commit ->
            case live(P, E, R) andalso maps:get(state, R) =:= started of
                true ->
                    I = maps:get(intent, E#execution.result),
                    Request = maps:with([key, kind, effect, input, duration_ms, until_unix_ms, signal_name, timeout_ms,
                        child, detached, keys, event_type, filter, outcome, result, receipt_ref, retry_after_ms, output_schema, question, answer_schema, signal_schema,
                        limiter, limit_key, units, wait_ms, acquired_key, store, memory_key, value, expected_revision, branches, prefix, 'after', ttl_ms, limit, name, comment, cache, circuit_breaker, compensate, retry], Cmd),
                    case Journal of
                        journal_begin ->
                            case loom_journal:begin_record(O, I, Request) of
                                {submit, _, _} = Pending -> {journal_submit, I, Pending};
                                Reply -> Reply
                            end;
                        journal_commit -> loom_journal:commit(O, I, Request)
                    end;
                false -> err(lease_expired)
            end;
        {Runtime, _, true} -> runtime(Runtime,O,Cmd,P,E,R)
    end.
runtime(runtime_status,_,_,P,E,R)->
    {ok,#{schema_version=>1,runtime_session=>maps:get(runtime_session,R,null),
        allowed=>live(P,E,R) andalso maps:get(state,R)=:=started}};
runtime(Action,O,Cmd,P,E,R)->
    Session=maps:get(runtime_session,R,none), Id=maps:get(session_id,Cmd),
    Live=live(P,E,R) andalso maps:get(state,R)=:=started,
    Transition=case {Action,Session,Live} of
        {runtime_prepare,none,true}->
            case loom_store:runtime_binding(loom_services:store(O),Id) of
                none->{ok,#{session_id=>Id,state=>prepared}};
                _->err(runtime_conflict)
            end;
        {runtime_prepare,#{session_id:=Id},true}->{ok,Session};
        {runtime_bound,#{session_id:=Id,state:=State},true} when State=:=prepared;State=:=running ->
            {ok,Session#{state=>running}};
        {runtime_stopped,#{session_id:=Id,state:=stopped,receipt_ref:=Ref},_}->
            case maps:get(receipt_ref,Cmd)=:=Ref of true->{ok,Session};false->err(idempotency_conflict) end;
        {runtime_stopped,#{session_id:=Id},_}->{ok,Session#{state=>stopped,receipt_ref=>maps:get(receipt_ref,Cmd)}};
        {_,_,false}->err(lease_expired);
        _->err(runtime_conflict)
    end,
    case Transition of
        {ok,Next}->save(O,E,R#{runtime_session=>Next}),{ok,#{schema_version=>1,runtime_session=>Next}};
        Error->Error
    end.

start(O, P, E, R) ->
    case maps:find(start_reply, R) of
        {ok, Reply} -> {ok, Reply};
        error -> case {live(P, E, R) andalso maps:get(state, R) =:= claimed, paused(P)} of
            {true, false} ->
                Reply = #{schema_version => 1, started => true, lease_until_unix_ms => maps:get(lease_until, R)},
                I = maps:get(intent, E#execution.result),
                %% An injected lease loss (loom_fault): the worker runs on as a zombie.
                Lease = case loom_fault:hit(O, lose_lease, maps:with([workflow_id, task_id, generation], I)) of
                    true -> now_ms();
                    false -> maps:get(lease_until, R)
                end,
                save(O, E, R#{state => started, start_reply => Reply, lease_until => Lease}), {ok, Reply};
            %% A paused run starts nothing: the claim holds until its lease lapses,
            %% and the attempt is offered again after the unpause.
            {true, true} -> err(run_paused);
            {false, _} -> err(lease_expired)
        end
    end.
heartbeat(O, Cmd, P, E, R) ->
    Seq = maps:get(sequence, Cmd), Last = maps:get(sequence, R),
    case {Seq, maps:find(heartbeat_reply, R)} of
        {Last, {ok, Reply}} -> {ok, Reply};
        _ when Seq =< Last -> err(stale_sequence);
        _ ->
            Cancel = maps:get(cancel_requested, R) orelse P#project.status =/= active,
            case now_ms() < maps:get(lease_until, R) andalso maps:get(state, R) =:= started of
                true ->
                    Expiry = case Cancel of true -> maps:get(lease_until, R); false -> expiry(O, E) end,
                    Reply = #{schema_version => 1, sequence => Seq, lease_until_unix_ms => Expiry, lease_ms => lease_ms(O, E),
                        server_time_unix_ms => now_ms(), cancel_requested => Cancel},
                    save(O, E, R#{sequence => Seq, lease_until => Expiry, heartbeat_reply => Reply}), {ok, Reply};
                false -> err(lease_expired)
            end
    end.
complete(O, Cmd, P, E, R) ->
    I = maps:get(intent, E#execution.result),
    Result = maps:merge(identity(I), maps:with([outcome, output, receipt_ref, usage_microunits, progress, retryable, retry_after_ms], Cmd)),
    case maps:find(reported_result, R) of
        %% No-start proofs belong to the service, not to a worker completion.
        %% Echoing one must not try to replay a nonexistent completion receipt.
        {ok, Result} when is_map_key(completion_reply, R) -> {ok, maps:get(completion_reply, R)};
        {ok, Old} ->
            %% Usage can arrive after an otherwise immutable completion. Allow
            %% only the first missing usage field, under the same claim/receipt;
            %% neither execution result nor an existing charge may be replaced.
            case maps:find(original_completion, R) of
                {ok, #{result := Result, reply := OriginalReply}} -> {ok, OriginalReply};
                _ ->
                    AddUsage = not maps:is_key(usage_microunits, Old) andalso
                        maps:is_key(usage_microunits, Result) andalso
                        maps:remove(usage_microunits, Result) =:= Old andalso
                        not maps:is_key(original_completion, R),
                    case AddUsage andalso element(1, loom_protocol:validate_result(I, Result)) =:= ok of
                        true ->
                            Reply = #{schema_version => 1, recorded => true,
                                requires_reconciliation => not observable(P, E, R)},
                            save(O, E, R#{reported_result => Result, completion_reply => Reply,
                                original_completion => #{result => Old, reply => maps:get(completion_reply, R)}}),
                            {ok, Reply};
                        false -> err(idempotency_conflict)
                    end
            end;
        error -> case {maps:is_key(start_reply, R), loom_protocol:validate_result(I, Result)} of
            {true, {ok, _}} ->
                Reply = #{schema_version => 1, recorded => true, requires_reconciliation => not observable(P, E, R)},
                Delivery = maps:with([push], Cmd),
                save(O, E, maps:merge(R#{state => reported, reported_result => Result, completion_reply => Reply}, Delivery)), {ok, Reply};
            %% A worker may not execute before `start` succeeds: say so, rather
            %% than suggest its result was malformed.
            {false, _} -> err(attempt_not_started);
            _ -> err(invalid_result) end
    end.
save(O, E, R) -> loom_store:put(loom_services:store(O), executions,
    E#execution{heartbeat_at = now_ms(), result = (E#execution.result)#{remote_worker => R}}).
live(P, E, R) -> P#project.status =:= active andalso E#execution.status =:= running andalso
    not maps:get(cancel_requested, R) andalso now_ms() < maps:get(lease_until, R, maps:get(deadline_unix_ms, maps:get(intent, E#execution.result))).
expiry(O, E) -> min(now_ms() + lease_ms(O, E), maps:get(deadline_unix_ms, maps:get(intent, E#execution.result))).
%% How long a claim or heartbeat holds an attempt: the operation's `lease_ms`, else
%% the instance's `remote.lease_ms`, else 30 s. A worker that stops renewing for this
%% long is lost, and its step recovers. Workers renew at a third of it at most.
lease_ms(O, #execution{result = #{intent := #{operation := Name, operation_version := Version}}}) ->
    Default = maps:get(lease_ms, maps:get(remote, O, #{}), 30000),
    maps:get(lease_ms, loom_operations:find({Name, Version}, O, #{}), Default).
now_ms() -> loom_clock:now_ms().
await(O, I) ->
    loom_remote_wake:watch(maps:get(attempt_id, I), maps:get(workflow_id, I), fun() -> await(O, I, 100) end).
await(O, I, Delay) ->
    Store = loom_services:store(O),
    {E, P} = loom_store:read_transaction(Store, fun() ->
        {ok, Execution} = loom_store:get(Store, executions, maps:get(attempt_id, I)),
        {ok, Project} = loom_store:get(Store, projects, Execution#execution.project_id),
        {Execution, Project}
    end),
    R = maps:get(remote_worker, E#execution.result),
    %% Cooperative cancellation may report before runtime cleanup finishes. Keep
    %% watching within the grace window, then preserve uncertainty if it expires.
    CleanupPending = maps:get(cancel_requested, R, false) andalso not runtime_stopped(R),
    case {unstarted_cancellation(E), observable(P, E, R), maps:find(reported_result, R)} of
        {{ok, Proof}, _, _} -> Proof;
        {_, true, {ok, Result}} when not CleanupPending -> Result;
        %% Never claimed before its deadline: nothing can have run.
        {_, false, error} when map_get(state, R) =:= queued; map_get(state, R) =:= paused -> not_started(I);
        %% Claimed, but its lease lapsed before the worker started it: without a
        %% start receipt the worker never had permission to execute. Release the
        %% claim and offer the same attempt again.
        {_, false, error} when map_get(state, R) =:= claimed, not is_map_key(start_reply, R),
                E#execution.status =:= running, P#project.status =:= active,
                not map_get(cancel_requested, R) ->
            case release_unstarted(O, E#execution.id) of
                released -> loom_remote_wake:notify(maps:get(instance_id, I), maps:get(scope, I));
                parked -> ok;
                kept -> timer:sleep(100)
            end,
            await(O, I, 100);
        {_, false, _} -> uncertain(I);
        _ -> await_change(O, I, Delay, R)
    end.
%% Offered, but no worker has it: only a request, which wakes this process, a run that
%% stops, which does too, or the deadline changes that. There can be a thousand such
%% attempts, so they read their rows rarely. A claimed attempt is read every second.
await_change(O, I, Delay, #{state := State}) when State =:= queued; State =:= paused ->
    Timer = loom_clock:send_at(maps:get(deadline_unix_ms, I), self(), {loom_remote_wake, changed}),
    Woken = loom_remote_wake:pause(Delay),
    loom_clock:cancel(Timer),
    again(O, I, Woken, min(Delay * 2, 30000));
await_change(O, I, Delay, _) ->
    Now = min(Delay, 1000),
    again(O, I, loom_remote_wake:pause(Now), min(Now * 2, 1000)).
again(O, I, woken, _) -> await(O, I, 100);
again(O, I, timeout, Next) -> await(O, I, Next).
paused(P) -> maps:is_key(pause, loom_workflow:metadata(P)).

%% A paused run offers no remote attempt. Pausing parks every attempt no worker
%% has claimed (state `paused`), so discovery and push delivery, which list only
%% `queued` attempts, skip it with no further read; unpausing queues them again.
%% Both are writes of the pause's own transaction, and an attempt dispatched or
%% released while its run is paused is parked as it is written (hold/2). A worker
%% that claimed before the pause cannot start (start/4): `run_paused`.
park(P, Options) -> parked(P, Options, queued, paused).
unpark(P, Options) -> parked(P, Options, paused, queued).
parked(P, Options, From, To) ->
    [{executions, E#execution{result = Result#{remote_worker => RW#{state => To}}}} ||
        E = #execution{status = running, result = Result = #{remote_worker := RW = #{state := S}}}
            <- loom_store:workflow_records(loom_services:store(Options), executions, P#project.id), S =:= From].
hold(P, E = #execution{status = running, result = Result = #{remote_worker := RW = #{state := queued}}}) ->
    case paused(P) of
        true -> E#execution{result = Result#{remote_worker => RW#{state => paused}}};
        false -> E
    end;
hold(_, E) -> E.
release_unstarted(O, Id) ->
    Store = loom_services:store(O),
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, executions, Id) of
            {ok, E = #execution{status = running, project_id = Run, result = #{remote_worker := R = #{state := claimed}}}} ->
                {ok, P} = loom_store:get(Store, projects, Run),
                Held = maps:is_key(start_reply, R) orelse maps:get(cancel_requested, R)
                    orelse now_ms() < maps:get(lease_until, R),
                case Held of
                    true -> kept;
                    false ->
                        %% Offered again, unless the run is paused (park/2).
                        State = case paused(P) of true -> paused; false -> queued end,
                        ok = save(O, E, (maps:without([worker_id, worker_instance, worker_build, claim_id,
                            lease_until, sequence, claim_reply, pool_granted], R))#{state => State}),
                        case State of queued -> released; paused -> parked end
                end;
            _ -> kept
        end
    end).
%% What the mailbox knows of an attempt: a worker's report, a runtime session
%% still live, an uncertain attempt no worker ever started, or nothing.
report(O, I) ->
    {ok, E} = loom_store:get(loom_services:store(O), executions, maps:get(attempt_id, I)),
    R = maps:get(remote_worker, E#execution.result),
    case {runtime_stopped(R), maps:find(reported_result, R)} of
        {false, _} -> runtime_live;
        {true, {ok, Result}} -> {reported, Result};
        {true, error} when E#execution.status =:= uncertain, not is_map_key(start_reply, R) -> unstarted;
        {true, error} -> none
    end.

%% A remote attempt no worker started (no start receipt, so no permission to
%% execute) cannot have run. Where nothing will watch it any more, it ends
%% cancelled with Loom's not-started proof, which resume and cancel accept.
stop_unstarted(E = #execution{id = Id, result = Result = #{remote_worker := R, intent := I}}) ->
    Reported = maps:is_key(reported_result, R) andalso not maps:get(not_started, R, false),
    case maps:is_key(start_reply, R) orelse Reported of
        true -> false;
        false ->
            Proof = maps:get(reported_result, R, (identity(I))#{outcome => cancelled, output => null,
                receipt_ref => <<"loom:not-started:", Id/binary>>, usage_microunits => 0}),
            Now = now_ms(),
            {ok, E#execution{status = cancelled, finished_at = Now, heartbeat_at = Now,
                result = Result#{budget_usage => 0, budget_receipt => maps:get(receipt_ref, Proof),
                    operation_result => Proof,
                    remote_worker => R#{cancel_requested => true, not_started => true, reported_result => Proof}}}}
    end;
stop_unstarted(_) -> false.
inspect(O, I) ->
    {ok, E} = loom_store:get(loom_services:store(O), executions, maps:get(attempt_id, I)),
    R = maps:get(remote_worker, E#execution.result),
    case runtime_stopped(R) of
        false -> uncertain(I);
        true -> maps:get(reported_result, R, uncertain(I))
    end.
runtime_stopped(R) ->
    case maps:get(runtime_session, R, none) of
        none -> true;
        #{state := stopped} -> true;
        _ -> false
    end.
identity(I) -> maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id, operation_id, generation, input_digest], I).
uncertain(I) -> (identity(I))#{outcome => uncertain, output => null}.
not_started(I) -> (identity(I))#{outcome => failed, output => #{<<"reason">> => <<"not_started">>}}.
request_cancel(O, Id) ->
    Result = request_cancel_transaction(O, Id),
    loom_remote_wake:changed(Id),
    Result.
request_cancel_transaction(O, Id) ->
    Store = loom_services:store(O),
    loom_store:transaction(Store, fun() -> case loom_store:get(Store, executions, Id) of
        {ok, E = #execution{result = #{remote_worker := R}}} ->
            Grace=maps:get(cancel_grace_ms,maps:get(remote,O,#{}),0),
            Deadline=maps:get(cancel_until,R,min(now_ms()+Grace,maps:get(lease_until,R,now_ms()+Grace))),
            %% Claim/start and cancellation serialize under the same writer lock.
            %% Without a start receipt the worker never had permission to execute.
            Next = R#{cancel_requested => true,cancel_until=>Deadline},
            case maps:is_key(start_reply, R) of
                false ->
                    I = maps:get(intent, E#execution.result),
                    Proof = (identity(I))#{outcome => cancelled, output => null,
                        receipt_ref => <<"loom:not-started:", Id/binary>>, usage_microunits => 0},
                    NoUsage = E#execution{result = (E#execution.result)#{budget_usage => 0,
                        budget_receipt => maps:get(receipt_ref, Proof)}},
                    save(O, NoUsage, Next#{not_started => true, reported_result => Proof});
                true -> save(O, E, Next)
            end;
        _ -> ok end end).

unstarted_cancellation(#execution{result = #{remote_worker :=
        #{not_started := true, cancel_requested := true, reported_result := Proof} = R}}) ->
    case maps:is_key(start_reply, R) of false -> {ok, Proof}; true -> false end;
unstarted_cancellation(_) -> false.
%% Settlement must preserve a concurrently committed worker receipt.
merge(E = #execution{id = Id}, Store) ->
    case loom_store:get(Store, executions, Id) of
        {ok, #execution{result = #{remote_worker := #{state := admitted}}}} -> E;
        {ok, #execution{result = #{remote_worker := R}}} -> E#execution{result = (E#execution.result)#{remote_worker => R}};
        _ -> E end.
projection(#execution{result = Result}) ->
    R = maps:get(remote_worker, Result, #{}),
    #{state => maps:get(state, R, not_applicable), cancel_requested => maps:get(cancel_requested, R, false),
        runtime_session => maps:get(runtime_session,R,null), pool => maps:get(pool,Result,null),
        lease_until_unix_ms => maps:get(lease_until, R, null), sequence => maps:get(sequence, R, 0), completion_recorded => maps:is_key(reported_result, R),
        worker_instance => maps:get(worker_instance, R, null), worker_build => maps:get(worker_build, R, null),
        push => maps:get(push, R, null)}.
valid(discover, C, Cmd) when is_map(Cmd) ->
    Ops=maps:get(operations,Cmd,[]),After=maps:get(after_id,Cmd,<<>>),Limit=maps:get(limit,Cmd,32),
    Wait=maps:get(wait_ms,Cmd,0),
    element(1,loom_protocol:validate(context,C))=:=ok andalso
    is_integer(Wait) andalso Wait>=0 andalso Wait=<25000 andalso
    lists:all(fun(K)->lists:member(K,[operations,after_id,limit,labels,worker_instance,build_id,wait_ms]) end,maps:keys(Cmd)) andalso
    worker_placement(Cmd) andalso
    is_binary(After) andalso byte_size(After)=<256 andalso
    is_integer(Limit) andalso Limit>=1 andalso Limit=<64 andalso
    is_list(Ops) andalso length(Ops)>=1 andalso length(Ops)=<32 andalso
    lists:all(fun(#{operation:=Name,version:=V}=Op)->map_size(Op)=:=2 andalso id(Name) andalso id(V);(_)->false end,Ops);
valid(A, C, Cmd) when is_map(Cmd) ->
    Keys = case A of
        runtime_prepare -> [workflow_id,attempt_id,claim_id,session_id];
        runtime_bound -> [workflow_id,attempt_id,claim_id,session_id];
        runtime_stopped -> [workflow_id,attempt_id,claim_id,session_id,receipt_ref];
        pending -> [workflow_id]; complete -> [workflow_id, attempt_id, claim_id, outcome, output, receipt_ref];
        journal_begin -> [workflow_id, attempt_id, claim_id, key];
        stream_emit -> [workflow_id, attempt_id, claim_id, channel];
        metadata -> [workflow_id, attempt_id, claim_id, updates];
        journal_commit -> [workflow_id, attempt_id, claim_id, key, outcome];
        heartbeat -> [workflow_id, attempt_id, claim_id, sequence]; _ -> [workflow_id, attempt_id, claim_id] end,
    Optional = case A of complete -> [usage_microunits, progress, retryable, retry_after_ms, push];
        journal_begin -> [effect, input, kind, duration_ms, until_unix_ms, signal_name, timeout_ms, child, detached, keys, event_type, filter, output_schema, question, answer_schema, signal_schema,
            limiter, limit_key, units, wait_ms, acquired_key, store, memory_key, value, expected_revision, branches, prefix, 'after', ttl_ms, limit, name, comment, cache, circuit_breaker, compensate, retry];
        journal_commit -> [result, receipt_ref, retry_after_ms]; stream_emit -> [data]; claim -> [labels, worker_instance, build_id]; pending -> [labels, worker_instance, build_id]; _ -> [] end,
    lists:member(A, [pending, claim, start, heartbeat, complete, status, runtime_prepare, runtime_bound, runtime_stopped, runtime_status, journal_begin, journal_commit, stream_emit, metadata]) andalso
        element(1, loom_protocol:validate(context, C)) =:= ok andalso
        lists:all(fun(K) -> maps:is_key(K, Cmd) end, Keys) andalso
        lists:all(fun(K) -> lists:member(K, Keys ++ Optional) end, maps:keys(Cmd)) andalso
        lists:all(fun(K) -> id(maps:get(K, Cmd)) end, [K || K <- [workflow_id, attempt_id, claim_id, receipt_ref, session_id], maps:is_key(K, Cmd)]) andalso
        worker_placement(Cmd) andalso
        push_evidence(maps:get(push, Cmd, none)) andalso
        (A =/= heartbeat orelse (is_integer(maps:get(sequence, Cmd)) andalso maps:get(sequence, Cmd) > 0 andalso maps:get(sequence, Cmd) =< 9007199254740991)) andalso
        (A =/= complete orelse lists:member(maps:get(outcome, Cmd), [completed, failed, cancelled, uncertain, yielded])) andalso
        (A =/= complete orelse lists:member(maps:get(retryable, Cmd, true), [true, false])) andalso
        (A =/= complete orelse (fun(V) -> is_integer(V) andalso V >= 0 andalso V =< 86400000 end)(maps:get(retry_after_ms, Cmd, 0)));
valid(_, _, _) -> false.
id(B) -> is_binary(B) andalso byte_size(B) > 0 andalso byte_size(B) =< 256 andalso unicode:characters_to_binary(B, utf8, utf8) =:= B.
%% How a push endpoint answered, reported by its dispatcher with the completion.
push_evidence(none) -> true;
push_evidence(#{<<"endpoint">> := Endpoint, <<"invocations">> := N, <<"result">> := Result} = P) ->
    lists:all(fun(K) -> lists:member(K, [<<"endpoint">>, <<"invocations">>, <<"result">>, <<"status">>,
        <<"latency_ms">>, <<"error">>]) end, maps:keys(P)) andalso
    id(Endpoint) andalso is_integer(N) andalso N >= 1 andalso N =< 100000 andalso
    lists:member(Result, [<<"completed">>, <<"lost">>, <<"unreachable">>]) andalso
    (fun(S) -> S =:= null orelse (is_integer(S) andalso S >= 100 andalso S =< 599) end)(maps:get(<<"status">>, P, null)) andalso
    (fun(L) -> is_integer(L) andalso L >= 0 andalso L =< 86400000 end)(maps:get(<<"latency_ms">>, P, 0)) andalso
    (fun(Er) -> Er =:= null orelse (is_binary(Er) andalso byte_size(Er) =< 200) end)(maps:get(<<"error">>, P, null));
push_evidence(_) -> false.
worker_placement(Cmd) ->
    loom_protocol:labels(maps:get(labels, Cmd, #{})) andalso
        (not maps:is_key(worker_instance, Cmd) orelse id(maps:get(worker_instance, Cmd))) andalso
        (not maps:is_key(build_id, Cmd) orelse id(maps:get(build_id, Cmd))).
err(Code) -> loom_workflow:error_result(Code).

%% A timely recorded result survives watcher delay; a late report cannot revive it.
observable(P,E,R) ->
    Recorded=case maps:get(completion_reply,R,#{}) of #{requires_reconciliation:=false}->true;_->false end,
    Live=live(P,E,R) orelse (P#project.status=:=active andalso E#execution.status=:=running andalso
        not maps:get(cancel_requested,R) andalso Recorded),
    Cleanup=P#project.status=:=cancelling andalso E#execution.status=:=running andalso
        maps:get(cancel_requested,R) andalso now_ms()<maps:get(cancel_until,R,0) andalso now_ms()<maps:get(lease_until,R,0),
    Live orelse Cleanup.

mark(#{dispatch:=remote}=Reg,R)->loom_pool:mark(Reg,R#{remote_worker=>#{state=>admitted,cancel_requested=>false}});
mark(_,R)->R.
%% A run that another run waits for has the engine's own bound (loom_admission_queue).
max_outstanding(#{when_full := wait}, true) -> 1024;
max_outstanding(O, _) -> maps:get(max_outstanding,maps:get(remote,O,#{}),64).
nested(P) ->
    W=loom_workflow:metadata(P),
    maps:is_key(orchestrated_parent,W) orelse maps:is_key(called_by,W).
admit(O,Registration,P,Admission) ->
    Max=max_outstanding(O,nested(P)),
    case maps:get(dispatch,Registration,execute)=:=remote andalso
        loom_store:remote_held_count(loom_services:store(O))>=Max of
        true->Admission#{reserved=>false,reason=>remote_limit_reached,limit=>Max};
        false->Admission
    end.
%% Placement of a remote attempt, fixed when it is queued: labels a worker must
%% (and should) have from its step, and, for a sticky definition, the worker
%% instance that claimed the run's latest remote attempt; for a pinned run, its
%% worker build (loom_worker_build).
placement(Store,P,T,#{dispatch:=remote},R0) ->
    W=loom_workflow:metadata(P),
    R=case maps:find(worker_build,W) of {ok,Build}->R0#{worker_build=>Build}; error->R0 end,
    Step=case [S || S <- maps:get(steps,maps:get(definition,W)),
            maps:get(maps:get(id,S),maps:get(task_ids,W),none)=:=T#task.id] of [S0|_]->S0; []->#{} end,
    Placed=case maps:find(placement,Step) of {ok,Pl}->R#{placement=>Pl}; error->R end,
    case maps:find(sticky,maps:get(definition,W)) of
        error->Placed;
        {ok,Mode}->
            Claimed=[{Q,Inst} || #execution{queued_at=Q,result=#{remote_worker:=#{worker_instance:=Inst}}}
                <- loom_store:workflow_records(Store,executions,P#project.id)],
            case lists:reverse(lists:sort(Claimed)) of
                []->Placed;
                [{_,Last}|_]->Placed#{sticky=>#{mode=>Mode,worker_instance=>Last,since_unix_ms=>now_ms()}}
            end
    end;
placement(_,_,_,_,R) -> R.

%% A soft binding lets any matching worker claim after this long.
-define(SOFT_STICKY_MS, 5000).
eligible(E=#execution{result=R},Labels,Instance,Build,Current,Now) ->
    Require=maps:get(require,maps:get(placement,R,#{}),#{}),
    maps:with(maps:keys(Require),Labels)=:=Require andalso
    lists:member(loom_worker_build:required(E,Current),[none,Build]) andalso
    case maps:get(sticky,R,none) of
        none->true;
        #{worker_instance:=Instance}->true;
        #{mode:=hard}->false;
        #{mode:=soft,since_unix_ms:=Since}->Now>=Since+?SOFT_STICKY_MS
    end.
score(#execution{result=R},Labels,Instance) ->
    Prefer=maps:get(prefer,maps:get(placement,R,#{}),#{}),
    Bound=case maps:get(sticky,R,none) of #{worker_instance:=Instance}->100; _->0 end,
    Bound+length([K || {K,V} <- maps:to_list(Prefer), maps:get(K,Labels,none)=:=V]).
placed(O,P,E,Cmd,Actor) ->
    Current=loom_worker_build:current(O,maps:get(scope,maps:get(context,loom_workflow:metadata(P)))),
    eligible(E,maps:get(labels,Cmd,#{}),instance(Cmd,Actor),maps:get(build_id,Cmd,null),Current,now_ms()).
instance(Cmd,Actor) -> maps:get(worker_instance,Cmd,Actor).

%% With `wait_ms`, a first page with nothing to claim waits until an attempt is
%% queued in the scope (loom_remote_wake) or the wait passes, then answers. A later
%% page (`after_id`) never waits: the worker is paging through a backlog.
discover_waiting(O,C,Cmd) ->
    case {maps:get(wait_ms,Cmd,0),maps:get(after_id,Cmd,<<>>)} of
        {Wait,<<>>} when Wait>0 ->
            Plain=maps:remove(wait_ms,Cmd),
            loom_remote_wake:wait(fun() -> discover(O,C,Plain) end,
                fun({ok,#{attempts:=[_|_]}}) -> true; ({ok,_}) -> false; (_) -> true end,
                {maps:get(instance_id,O),[maps:get(scope,C)],Wait});
        _ -> discover(O,C,maps:remove(wait_ms,Cmd))
    end.

rank(#execution{result=R}) ->
    case maps:get(priority,R,normal) of critical->3;high->2;normal->1;low->0 end.
discover(O,C,Cmd) ->
    case loom_authorization:check(O,worker_discover,C,Cmd) of
        ok ->
            Limit=maps:get(limit,Cmd,32), After=maps:get(after_id,Cmd,<<>>),
            Rows=loom_store:remote_page(loom_services:store(O),maps:get(scope,C),After,Limit),
            Operations=maps:get(operations,Cmd),
            Labels=maps:get(labels,Cmd,#{}), Instance=instance(Cmd,maps:get(id,maps:get(actor,C))), Now=now_ms(),
            Build=maps:get(build_id,Cmd,null), Current=loom_worker_build:current(O,maps:get(scope,C)),
            Ranked=[{-rank(E),-score(E,Labels,Instance),N,#{workflow_id=>E#execution.project_id,attempt_id=>E#execution.id,
                operation=>maps:get(operation,I),operation_version=>maps:get(operation_version,I)}} ||
                {N,E=#execution{result=#{intent:=I,remote_worker:=#{state:=queued}}}} <- lists:enumerate(Rows),
                lists:member(#{operation=>maps:get(operation,I),version=>maps:get(operation_version,I)},Operations),
                now_ms()<maps:get(deadline_unix_ms,I),
                eligible(E,Labels,Instance,Build,Current,Now),
                loom_authorization:check(O,worker_pending,C,I)=:=ok],
            %% Higher submission priority first within the page, then attempts that
            %% prefer this worker's labels or are bound to it; otherwise page order.
            Items=[Item || {_,_,_,Item} <- lists:sort(Ranked)],
            {ok,#{schema_version=>1,attempts=>Items,scan_complete=>length(Rows)<Limit,
                after_id=>case length(Rows)=:=Limit of true->(lists:last(Rows))#execution.id;false-><<>> end}};
        Error->Error
    end.
