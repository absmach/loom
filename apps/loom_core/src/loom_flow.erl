%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Run flow control declared on a workflow definition: per-key concurrency,
%% throttling, debounce and priority-ordered queues.
%%
%% A definition's optional `flow` names a key (a path into the run input; runs
%% without the path share the `null` key) and any of:
%%
%%   max_running  at most this many runs per key are active, cancelling or
%%                suspended at once.
%%   strategy     what happens when max_running is reached: `queue` (default)
%%                holds the new run; `cancel_newest` rejects it with
%%                `flow_limit_reached`; `cancel_in_progress` cancels the oldest
%%                running runs (and every queued one) so the newest runs next.
%%   rate         at most `limit` starts per key in any `period_ms` window.
%%   debounce     a run waits `wait_ms`; a newer submission with the same key
%%                cancels it (`superseded`) and waits again, so only the last
%%                of a burst runs. `max_wait_ms` bounds the total delay.
%%   max_queued   bound on held runs per key (default 1,000).
%%
%% Runs that cannot start are stored with status `held` and start, in
%% priority then arrival order, as runs finish, windows pass or debounce waits
%% end. Each released run's deadline starts at release, capped by a parent's.
%%
%% Admission saves a run before counting it, under the store's writer lock, so
%% concurrent submissions cannot exceed a limit and a crash cannot leave a
%% counted run that does not exist. Terminal runs free their slot when next
%% read, and a terminal transition wakes the release loop at once.
-module(loom_flow).
-include_lib("loom_store/include/loom_store.hrl").
-export([wrap/4, adopt/2, release_due/2, kick/1, cancel_held/3, expire_held/3, cancel_suspended/3]).

-define(INDEX, flow_index).
-define(MAX_KEYS, 1024).
-define(DEFAULT_QUEUED, 1000).
-define(MAX_DEADLINE, 9007199254740991).

%% Wrap a submission's start function. Definitions without `flow` start as before.
wrap(Options, Context, Command, Start) ->
    case maps:find(flow, maps:get(definition, Command)) of
        error -> Start;
        {ok, Flow} -> fun(Project) -> admit(Options, Context, Flow, Project, Start) end
    end.

admit(Options, Context, Flow, Project, Start) ->
    Store = loom_services:store(Options), Scope = maps:get(scope, Context),
    W = loom_workflow:metadata(Project), Name = maps:get(name, maps:get(definition, W)),
    Key = key_value(Flow, maps:get(input, maps:get(submission, W))),
    Id = {Scope, Name, digest(Key)},
    Cap = maps:get(parent_deadline, Options, ?MAX_DEADLINE),
    Result = loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, projects, Project#project.id) of
            {ok, _} -> {error, {already_started, Project#project.id}};
            {error, not_found} ->
                Now = loom_clock:now_ms(),
                R0 = (prune(Store, record(Store, Id), Now))#{flow => Flow, key => Key},
                decide(Store, Options, Id, R0, Project, Cap, Now)
        end
    end),
    case Result of
        {ok, Reply, Started, Cancel} ->
            after_commit(Options, Started, Cancel, Project#project.id, Start),
            {ok, Reply};
        Other -> Other
    end.

decide(Store, Options, Id, R, Project, Cap, Now) ->
    Flow = maps:get(flow, R), Queued = maps:get(queued, R),
    Full = full(Flow, R),
    Strategy = maps:get(strategy, Flow, queue),
    Max = maps:get(max_queued, Flow, ?DEFAULT_QUEUED),
    Priority = priority(Project),
    case maps:find(debounce, Flow) of
        {ok, Debounce} ->
            %% Supersede every queued debounced run; inherit the oldest first arrival.
            Waiting = [E || E = #{debounce := true} <- Queued],
            First = lists:min([Now | [maps:get(first_at_unix_ms, E) || E <- Waiting]]),
            [cancel_queued(Store, Options, E, <<"superseded">>) || E <- Waiting],
            Due = case maps:find(max_wait_ms, Debounce) of
                {ok, MaxWait} -> min(Now + maps:get(wait_ms, Debounce), First + MaxWait);
                error -> Now + maps:get(wait_ms, Debounce)
            end,
            Kept = Queued -- Waiting,
            Entry = entry(Project, Priority, Now, #{debounce => true, due_at_unix_ms => Due, first_at_unix_ms => First, deadline_cap => Cap}),
            enqueue(Store, Options, Id, R#{queued => Kept}, Entry, Project, Max, Now);
        error when Full, Strategy =:= cancel_newest ->
            loom_workflow:error_result(flow_limit_reached);
        error when Full, Strategy =:= cancel_in_progress ->
            [cancel_queued(Store, Options, E, <<"superseded">>) || E <- Queued],
            Cancelling = maps:get(cancelling, R, []),
            Victims = lists:sublist([V || V <- maps:get(running, R), not lists:member(V, Cancelling)],
                max(0, length(maps:get(running, R)) - length(Cancelling) - maps:get(max_running, Flow) + 1)),
            Entry = entry(Project, Priority, Now, #{deadline_cap => Cap}),
            case enqueue(Store, Options, Id, R#{queued => [], cancelling => Cancelling ++ Victims}, Entry, Project, Max, Now) of
                {ok, Reply, Started, []} -> {ok, Reply, Started, Victims};
                Other -> Other
            end;
        error ->
            Entry = entry(Project, Priority, Now, #{deadline_cap => Cap}),
            enqueue(Store, Options, Id, R, Entry, Project, Max, Now)
    end.

entry(Project, Priority, Now, Extra) ->
    Base = Extra#{workflow_id => Project#project.id, priority => Priority, queued_at_unix_ms => Now},
    case loom_workflow:expires_at(Project) of
        null -> Base;
        At -> Base#{expires_at_unix_ms => At}
    end.

%% Cancel queued runs whose ttl_ms passed before they could start.
expire(Store, Options, R, Now) ->
    {Expired, Kept} = lists:partition(fun(E) -> maps:get(expires_at_unix_ms, E, infinity) =< Now end,
        maps:get(queued, R)),
    lists:foreach(fun(#{workflow_id := Id}) ->
        case loom_store:get(Store, projects, Id) of
            {ok, P = #project{status = held}} -> expire_held(Options, P, Now);
            _ -> ok
        end
    end, Expired),
    R#{queued => Kept}.

%% A held run whose ttl_ms passed: cancelled, marked expired. In a transaction.
expire_held(Options, P, Now) ->
    W = loom_workflow:metadata(P),
    Expired = P#project{status = cancelled, planning_context = #{workflow =>
        W#{hold => (maps:get(hold, W, #{}))#{status => expired, expired_at_unix_ms => Now}}}},
    _ = loom_workflow:save(Expired, maps:get(statuses, W), Options, workflow_hold_expired,
        #{<<"reason">> => <<"ttl_expired">>}),
    ok.

%% Add the new run to the queue, then start whatever fits. The new run is
%% saved once, as either active (released) or held.
enqueue(Store, Options, Id, R, Entry, Project, Max, Now) ->
    case length(maps:get(queued, R)) >= Max of
        true -> loom_workflow:error_result(flow_queue_full);
        false ->
            case length(index(Store)) >= ?MAX_KEYS andalso not lists:member(Id, index(Store)) of
                true -> loom_workflow:error_result(flow_backlog_full);
                false ->
                    {R1, Started} = release(Store, Options, R#{queued => maps:get(queued, R) ++ [Entry]}, Now,
                        {Project#project.id, Project}),
                    case lists:member(Project#project.id, [P#project.id || P <- Started]) of
                        true -> ok;
                        false -> save_held(Options, Project, Id, Now)
                    end,
                    put_record(Store, Id, R1),
                    {ok, #{schema_version => 1, workflow_id => Project#project.id}, Started, []}
            end
    end.

save_held(Options, Project, {_, Name, Digest}, Now) ->
    W = loom_workflow:metadata(Project),
    Held = Project#project{status = held, planning_context = #{workflow =>
        W#{hold => #{status => held, kind => flow, definition => Name, key_digest => Digest, held_at_unix_ms => Now}}}},
    _ = loom_workflow:save(Held, #{}, Options, workflow_submitted, #{<<"held">> => true, <<"flow">> => true}),
    ok.

%% Start queued runs in priority then arrival order while the key has room.
%% Entries still in a debounce wait are skipped, not blocking later ones.
release(Store, Options, R, Now, New) ->
    Flow = maps:get(flow, R),
    %% The queue is kept in arrival order; a stable sort on priority preserves it
    %% for equal priorities, even for runs queued in the same millisecond.
    Sorted = lists:sort(fun(A, B) -> rank(A) >= rank(B) end, maps:get(queued, R)),
    {Kept, Started, R1} = lists:foldl(fun(E, {Keep, Done, Acc}) ->
        Due = maps:get(due_at_unix_ms, E, 0) =< Now,
        case Due andalso not full(Flow, Acc) andalso not throttled(Flow, Acc, Now) of
            true ->
                case start(Store, Options, E, Now, New) of
                    {ok, P} -> {Keep, [P | Done], occupy(Flow, Acc, P#project.id, Now)};
                    gone -> {Keep, Done, Acc}
                end;
            false -> {[E | Keep], Done, Acc}
        end
    end, {[], [], R}, Sorted),
    KeptIds = [maps:get(workflow_id, E) || E <- Kept],
    {R1#{queued => [E || E <- maps:get(queued, R), lists:member(maps:get(workflow_id, E), KeptIds)]},
        lists:reverse(Started)}.

start(Store, Options, #{workflow_id := WId} = E, Now, {NewId, NewProject}) ->
    {Project, Type} = case WId =:= NewId of
        true -> {NewProject, workflow_submitted};
        false -> case loom_store:get(Store, projects, WId) of
            {ok, P = #project{status = held}} -> {P, workflow_released};
            _ -> {gone, none}
        end
    end,
    case Project of
        gone -> gone;
        _ ->
            W = loom_workflow:metadata(Project),
            Limit = maps:get(max_duration_ms, maps:get(limits, maps:get(definition, W))),
            Hold = #{status => released, kind => flow, started => false, released_at_unix_ms => Now},
            Next = Project#project{status = active, planning_context = #{workflow => W#{
                deadline => min(Now + Limit, maps:get(deadline_cap, E, ?MAX_DEADLINE)),
                hold => maps:merge(maps:get(hold, W, #{}), Hold)}}},
            Data = case Type of workflow_submitted -> #{<<"flow">> => true}; _ -> #{} end,
            {ok, loom_workflow:save(Next, maps:get(statuses, W), Options, Type, Data)}
    end.

occupy(Flow, R, WId, Now) ->
    Running = case maps:is_key(max_running, Flow) of
        true -> maps:get(running, R) ++ [WId];
        false -> maps:get(running, R)
    end,
    Starts = case maps:is_key(rate, Flow) of
        true -> maps:get(starts, R) ++ [Now];
        false -> maps:get(starts, R)
    end,
    R#{running => Running, starts => Starts}.

full(#{max_running := Max}, R) -> length(maps:get(running, R)) >= Max;
full(_, _) -> false.

throttled(#{rate := #{limit := Limit}}, R, _) -> length(maps:get(starts, R)) >= Limit;
throttled(_, _, _) -> false.

%% Forget finished runs and starts outside the rate window.
prune(Store, R, Now) ->
    Flow = maps:get(flow, R, #{}),
    Live = [Id || Id <- maps:get(running, R), live(Store, Id)],
    Window = case Flow of #{rate := #{period_ms := Period}} -> Now - Period; _ -> Now end,
    R#{running => Live, cancelling => [Id || Id <- maps:get(cancelling, R, []), lists:member(Id, Live)],
        starts => [T || T <- maps:get(starts, R), T > Window]}.

live(Store, Id) ->
    case loom_store:get(Store, projects, Id) of
        {ok, #project{status = S}} -> lists:member(S, [active, cancelling, suspended]);
        _ -> false
    end.

cancel_queued(Store, Options, #{workflow_id := Id}, Reason) ->
    case loom_store:get(Store, projects, Id) of
        {ok, P = #project{status = held}} ->
            W = loom_workflow:metadata(P),
            _ = loom_workflow:save(P#project{status = cancelled}, maps:get(statuses, W), Options,
                workflow_cancelled, #{<<"reason">> => Reason}),
            ok;
        _ -> ok
    end.

%% Start released runs after their transaction commits, and stop superseded
%% running runs through their coordinators.
after_commit(Options, Started, Cancel, NewId, Start) ->
    lists:foreach(fun(P) ->
        case P#project.id =:= NewId of
            true -> _ = Start(P);
            false -> start_project(Options, P)
        end
    end, Started),
    lists:foreach(fun(Id) -> stop(Options, Id) end, Cancel).

start_project(Options, Project) ->
    case registry(Options) of
        undefined -> ok;
        Registry ->
            Manager = loom_services:resolve({loom_service, Registry, loom_project_sup_sup}),
            _ = loom_project_sup_sup:start_project(Manager, Project, [], Options), ok
    end.

%% A failure is not an answer here: release_due/2 asks again.
stop(Options, Id) ->
    Store = loom_services:store(Options),
    case {registry(Options), loom_store:get(Store, projects, Id)} of
        {Registry, {ok, #project{status = Status}}} when Registry =/= undefined,
                (Status =:= active orelse Status =:= suspended) ->
            Manager = loom_services:resolve({loom_service, Registry, loom_project_sup_sup}),
            try loom_project_sup_sup:project_pid(Manager, Id) of
                {ok, Sup} ->
                    {_, Pid, _, _} = lists:keyfind(loom_project_coordinator, 1, supervisor:which_children(Sup)),
                    _ = gen_server:call(Pid, {flow_cancel, <<"superseded">>}, 10000), ok;
                %% A suspended run has no process after a restart.
                _ when Status =:= suspended -> _ = cancel_suspended(Options, Id, <<"superseded">>), ok;
                _ -> ok
            catch exit:_ -> ok end;
        _ -> ok
    end.

%% Nothing of a suspended run is running, so stopping it would wait for good. Its
%% effects settled, it ends now, as an operator's cancel would; with an effect still
%% unknown it stays suspended for an operator to inspect, and the newer run starts
%% once it ends. {ok, Cancelled} or unchanged.
cancel_suspended(Options, Id, Reason) ->
    Store = loom_services:store(Options),
    {ok, Current} = loom_store:get(Store, projects, Id),
    Attempts = loom_store:workflow_records(Store, executions, Id),
    case Current#project.status =:= suspended andalso loom_admission_hold:cancellable(Current, Attempts, Options) of
        true ->
            Audit = #{<<"expected_revision">> => maps:get(revision, loom_workflow:metadata(Current)),
                <<"reason">> => Reason},
            try loom_admission_hold:cancel(Current, Options, Audit) of
                {ok, Saved} -> {ok, Saved};
                _ -> unchanged
            catch error:stale_revision -> unchanged; error:{transaction_aborted, _} -> unchanged end;
        false -> unchanged
    end.

%% Called once a second, when a flow-controlled run finishes and when a
%% debounce wait or rate window ends. Returns the earliest future time a
%% queued run could start (`none` if only a finishing run can free one), so the
%% caller can wake exactly then instead of on its next tick.
release_due(Registry, Options) ->
    Store = loom_services:store(Options),
    Manager = loom_services:resolve({loom_service, Registry, loom_project_sup_sup}),
    lists:foldl(fun(Id, Wake) ->
        {Started, Next, Superseded} = loom_store:transaction(Store, fun() ->
            Now = loom_clock:now_ms(),
            Stored = record(Store, Id),
            {R1, S} = release(Store, Options, expire(Store, Options, prune(Store, Stored, Now), Now), Now, {none, none}),
            case R1 =:= Stored of
                true -> ok;
                false -> put_record(Store, Id, R1)
            end,
            {S, wake(R1, Now), maps:get(cancelling, R1, [])}
        end),
        [loom_project_sup_sup:start_project(Manager, P, [], Options) || P <- Started],
        %% Asked to stop when it was superseded, by a process that may have died or
        %% not reached it: ask until it does, or the newer run would wait for good.
        [stop(Options, V) || V <- Superseded],
        earliest(Wake, Next)
    end, none, index(Store)).

wake(#{queued := []}, _) -> none;
wake(R = #{queued := Queued, flow := Flow}, Now) ->
    Due = [D || #{due_at_unix_ms := D} <- Queued, D > Now] ++ [D || #{expires_at_unix_ms := D} <- Queued, D > Now],
    Window = case {Flow, maps:get(starts, R)} of
        {#{rate := #{period_ms := Period}}, [Oldest | _]} -> [Oldest + Period];
        _ -> []
    end,
    case Due ++ Window of
        [] -> none;
        Times -> lists:min(Times)
    end.

earliest(none, B) -> B;
earliest(A, none) -> A;
earliest(A, B) -> min(A, B).

%% Wake the instance's release loop without waiting for its next tick.
kick(Options) ->
    case registry(Options) of
        undefined -> ok;
        Registry ->
            try gen_server:cast(loom_services:resolve({loom_service, Registry, loom_instance_recovery}), flow_kick)
            catch exit:_ -> ok end
    end.

%% A run released from a definition pause joins its key's queue. Runs inside
%% the caller's store transaction; the caller then kicks the release loop.
adopt(Options, Project) ->
    W = loom_workflow:metadata(Project), Definition = maps:get(definition, W),
    case maps:find(flow, Definition) of
        error -> no_flow;
        {ok, Flow} ->
            Store = loom_services:store(Options), Now = loom_clock:now_ms(),
            Key = key_value(Flow, maps:get(input, maps:get(submission, W))),
            Name = maps:get(name, Definition),
            Id = {maps:get(scope, maps:get(context, W)), Name, digest(Key)},
            R = (prune(Store, record(Store, Id), Now))#{flow => Flow, key => Key},
            Entry = entry(Project, priority(Project), Now, #{}),
            Held = Project#project{planning_context = #{workflow => W#{hold => #{status => held, kind => flow,
                definition => Name, key_digest => digest(Key), held_at_unix_ms => Now}}}},
            _ = loom_workflow:save(Held, maps:get(statuses, W), Options, workflow_released,
                #{<<"held">> => true, <<"flow">> => true}),
            put_record(Store, Id, R#{queued => maps:get(queued, R) ++ [Entry]}),
            adopted
    end.

%% Cancel command on a run held by flow control.
cancel_held(Prepared, Options, Audit) ->
    Store = loom_services:store(Options), W = loom_workflow:metadata(Prepared),
    #{definition := Name, key_digest := Digest} = maps:get(hold, W),
    Id = {maps:get(scope, maps:get(context, W)), Name, Digest},
    loom_store:transaction(Store, fun() ->
        Saved = loom_workflow:save(Prepared#project{status = cancelled}, maps:get(statuses, W), Options,
            workflow_cancelled, Audit),
        R = record(Store, Id),
        put_record(Store, Id, R#{queued => [E || E = #{workflow_id := H} <- maps:get(queued, R), H =/= Prepared#project.id]}),
        {ok, Saved}
    end).

record(Store, Id) ->
    case loom_store:get(Store, capacity_controls, {flow, Id}) of
        {ok, #capacity_control{data = #{version := 1} = R}} -> R;
        _ -> #{version => 1, running => [], queued => [], starts => [], cancelling => []}
    end.

%% A key record is kept while it has running runs, starts in the window or
%% queued runs; the index names only keys with queued runs.
put_record(Store, Id, R) ->
    ok = loom_store:put(Store, capacity_controls, #capacity_control{id = {flow, Id}, data = R}),
    Keys = index(Store),
    Next = case maps:get(queued, R) of
        [] -> lists:delete(Id, Keys);
        _ -> lists:usort([Id | Keys])
    end,
    case Next =:= Keys of
        true -> ok;
        false -> ok = loom_store:put(Store, capacity_controls,
            #capacity_control{id = ?INDEX, data = #{version => 1, keys => Next}})
    end.

index(Store) ->
    case loom_store:get(Store, capacity_controls, ?INDEX) of
        {ok, #capacity_control{data = #{version := 1, keys := Keys}}} -> Keys;
        _ -> []
    end.

key_value(Flow, Input) ->
    case maps:find(key, Flow) of
        error -> null;
        {ok, []} -> null;
        {ok, Path} -> case loom_condition:lookup(Path, Input) of missing -> null; V -> V end
    end.

digest(Key) ->
    {ok, Hash} = loom_protocol:digest(payload, #{schema_version => 1, value => Key}), Hash.

priority(Project) ->
    maps:get(priority, maps:get(submission, loom_workflow:metadata(Project)), normal).

rank(#{} = E) -> rank(maps:get(priority, E, normal));
rank(critical) -> 3;
rank(high) -> 2;
rank(normal) -> 1;
rank(low) -> 0.

registry(Options) ->
    case maps:get(job_sup, Options, undefined) of
        {loom_service, Registry, _} -> Registry;
        _ -> undefined
    end.
