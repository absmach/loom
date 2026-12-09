%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% One local recovery owner serializes schedule commands and bounded due batches.
%% Cursor + occurrence intent commit before submission. Recovery reuses the exact
%% submission identity, never replays an already-created workflow or its effects.
%%
%% Backfill (`backfill_schedule`) queues every slot of a past range, at most
%% 1,000 per command and 8 commands per schedule, paused or not. Queued slots run
%% oldest first, as occurrences of kind `backfill` with an identity derived from
%% the command and slot, so a crash never runs one twice. With `overlap: forbid`
%% each waits for the previous run to finish instead of being skipped; otherwise
%% up to 10 slots start per pass. Every run of a schedule carries its slot
%% (`schedule` in its projection and operation envelopes).
%%
%% Overlap: `allow` starts every occurrence; `forbid` skips one that is due while
%% the previous run is unfinished; `buffer_one` keeps it (one at a time: a newer
%% one replaces it, recorded skipped as `superseded`) and starts it when the
%% previous run finishes; `cancel_other` also cancels the previous run, as the
%% schedule's owner with its `cancel` authority, so the newest starts soon.
-module(loom_schedule).
-include_lib("loom_store/include/loom_store.hrl").
-export([call/4, query/4, initialize/1, command/5, run_due/2, run_due/3]).
-define(MAX, 9007199254740991).
-define(MAX_BACKFILL_SLOTS, 1000).
-define(MAX_BACKFILLS, 8).
-define(BACKFILL_PER_PASS, 10).

%% The existing instance-wide 128-schedule contract also bounds SQL reads.
schedules(Options) ->
    case loom_store:bounded_list(store(Options), workflow_schedules, 128) of
        {ok, Rows} -> Rows;
        {error, query_limit_exceeded} -> error({loom_store, query_limit_exceeded})
    end.

call(Action, Instance, Context, Command) ->
    case loom_workflow:boundary(Action, Context, Command) of
        ok -> gen_server:call(loom_instance:service(Instance, loom_instance_recovery),
            {Action, Context, Command}, 30000);
        Error -> Error
    end.

initialize(Options) ->
    Schedules = schedules(Options),
    true = length(Schedules) =< 128,
    lists:foreach(fun(#workflow_schedule{id = {Scope, Id}, data = S}) ->
        1 = maps:get(version, S), #{scope := Scope} = maps:get(context, S),
        #{schedule_id := Id} = C = maps:get(template, S),
        {ok, _} = loom_protocol:validate(create_schedule, C),
        case maps:get(timezone, C) of
            <<"UTC">> -> ok;
            _ -> #{version := _, periods := [_ | _]} = maps:get(timezone_rules, S)
        end,
        {ok, _} = loom_protocol:validate(context, maps:get(context, S))
    end, Schedules), ok.

command(Action, Registry, Options, Context, Command) ->
    Store = store(Options), Key = key(Context, maps:get(schedule_id, Command)),
    ReceiptKey = key(Context, maps:get(command_id, Command)),
    {ok, Digest} = loom_protocol:digest(Action, Command), Actor = actor(Context),
    Result = loom_store:authorized_transaction(Store,
        fun() -> loom_store:get(Store, workflow_schedules, Key) end,
        fun(_) -> authorize(Options, action(Action), Context,
            (resource(Options, Key))#{command => Command, action => Action}) end,
        fun(Current) ->
            case loom_store:get(Store, schedule_commands, ReceiptKey) of
                {ok, #schedule_command{data = #{version := 1, actor_id := Actor,
                        digest := Digest, receipt := Receipt}}} -> {ok, Receipt};
                {ok, #schedule_command{data = #{version := 1, actor_id := Other}}} when Other =/= Actor -> err(forbidden);
                {ok, #schedule_command{data = #{version := 1}}} -> err(idempotency_conflict);
                {ok, _} -> err(unsupported_schedule_version);
                {error, not_found} ->
                    case apply_command(Action, Current, Options, Context, Command) of
                        {ok, S, Extra} ->
                            Receipt = maps:merge(#{schema_version => 1, instance_id => maps:get(instance_id, Options),
                                schedule_id => maps:get(schedule_id, Command), command_id => maps:get(command_id, Command),
                                scope => maps:get(scope, Context), actor_id => Actor, operation => Action,
                                revision => maps:get(revision, S), enabled => maps:get(enabled, S),
                                reason => maps:get(reason, Command), accepted_at_unix_ms => utc_ms()}, Extra),
                            ok = put_schedule(Store, Key, S),
                            ok = loom_store:put(Store, schedule_commands, #schedule_command{id = ReceiptKey,
                                data = #{version => 1, actor_id => Actor, digest => Digest, receipt => Receipt}}),
                            {new, Receipt};
                        Error -> Error
                    end
            end
        end),
    case Result of
        {new, Saved} ->
            case Action of trigger_schedule -> finish_pending(Registry, Options, Key); _ -> ok end,
            {ok, Saved};
        _ -> Result
    end.

apply_command(create_schedule, {error, not_found}, Options, Context, C) ->
    case loom_protocol:validate_definition(maps:get(definition, C), loom_operations:all(Options)) of
        {ok, _} -> case length(schedules(Options)) < 128 of
            true -> {ok, #{version => 1, template => C, context => Context, revision => 1,
                enabled => maps:get(enabled, C), next_due => loom_schedule_time:first(C),
                timezone_rules => loom_schedule_time:rules(C),
                last_sequence => 0, pending => null, created_at_unix_ms => utc_ms()}, #{}};
            false -> err(schedule_limit_reached)
        end;
        Error -> Error
    end;
apply_command(create_schedule, {ok, _}, _, _, _) -> err(schedule_exists);
apply_command(_, {error, not_found}, _, _, _) -> err(not_found);
apply_command(Action, {ok, #workflow_schedule{data = #{version := 1} = S}}, Options, Context, C) ->
    case maps:get(expected_revision, C) =:= maps:get(revision, S) of
        false -> err(stale_revision);
        true -> update(Action, Options, Context, C, S)
    end;
apply_command(_, _, _, _, _) -> err(unsupported_schedule_version).

update(set_schedule, Options, Context, C, #{revision := R} = S) when R < ?MAX ->
    case maps:get(enabled, C) andalso maps:get(next_due, S) =:= null of
        true -> err(schedule_exhausted);
        false -> {ok, (drop_buffered(Options, Context, C, S))#{revision => R + 1, enabled => maps:get(enabled, C)},
            #{expected_revision => R, previous_enabled => maps:get(enabled, S)}}
    end;
update(set_schedule, _, _, _, _) -> err(schedule_revision_exhausted);
update(trigger_schedule, Options, Context, C, #{pending := null, last_sequence := N} = S) when N < ?MAX ->
    case overlap(Options,S) of
        true->err(schedule_overlap);
        false->
            Identity = {manual, maps:get(command_id, C)},
            Occ = occurrence(Options, S, Context, Identity, #{kind => manual, status => pending,
                first_due_unix_ms => null, scheduled_for_unix_ms => null, missed_count => 0,
                trigger_command => C, reason => maps:get(reason, C)}),
            {ok, save_occurrence(Options, S, Occ), #{expected_revision => maps:get(revision, S),
                occurrence_id => maps:get(occurrence_id, Occ), sequence => N + 1}}
    end;
update(backfill_schedule, _, _, C, #{revision := R} = S) when R < ?MAX ->
    From = maps:get(start_at_unix_ms, C), Until = maps:get(end_before_unix_ms, C),
    Queue = maps:get(backfill, S, []),
    case {Until =< utc_ms(), length(Queue) < ?MAX_BACKFILLS,
            loom_schedule_time:slots(S, From, Until, ?MAX_BACKFILL_SLOTS)} of
        {false, _, _} -> err(backfill_in_future);
        {_, false, _} -> err(backfill_queue_full);
        {_, _, too_many} -> err(backfill_too_large);
        {_, _, {ok, []}} -> err(backfill_empty);
        {true, true, {ok, Slots}} ->
            Entry = #{command_id => maps:get(command_id, C), slots => Slots, total => length(Slots)},
            {ok, S#{revision => R + 1, backfill => Queue ++ [Entry]},
                #{expected_revision => R, slots => length(Slots), first_slot_unix_ms => hd(Slots),
                  last_slot_unix_ms => lists:last(Slots)}}
    end;
update(backfill_schedule, _, _, _, _) -> err(schedule_revision_exhausted);
update(trigger_schedule, _, _, _, #{pending := null}) -> err(schedule_exhausted);
update(trigger_schedule, _, _, _, _) -> err(schedule_busy).

%% Reads never enter the owner, advance time or submit an occurrence.
query(Type, Instance, Context, Query) ->
    case loom_workflow:boundary(Type, Context, Query) of
        ok -> read(Type, loom_instance:options(Instance), Context, Query);
        Error -> Error
    end.
read(schedule_list, Options, Context, Q) ->
    Scope = maps:get(scope, Context),
    case authorize(Options, list_schedules, Context, #{instance_id => maps:get(instance_id, Options), scope => Scope}) of
        ok ->
            Rows = schedules(Options),
            Visible = lists:sort([{Id, S} || #workflow_schedule{id = {Sc, Id}, data = #{version := 1} = S} <- Rows,
                Sc =:= Scope, Id > maps:get(after_id, Q),
                authorize(Options, read_schedule, Context, resource(Options, {Sc, Id})) =:= ok]),
            Page = lists:sublist(Visible, maps:get(limit, Q)),
            {ok, #{schema_version => 1, instance_id => maps:get(instance_id, Options), scope => Scope,
                schedules => [projection(Options, S) || {_, S} <- Page],
                next_cursor => case Page of [] -> maps:get(after_id, Q); _ -> element(1, lists:last(Page)) end,
                has_more => length(Visible) > length(Page)}};
        Error -> Error
    end;
read(schedule_result, Options, Context, Q) ->
    Actor = actor(Context),
    case loom_store:get(store(Options), schedule_commands, key(Context, maps:get(command_id, Q))) of
        {ok, #schedule_command{data = #{version := 1, actor_id := Actor, receipt := Receipt}}} ->
            case authorize(Options, read_schedule, Context, resource(Options, key(Context, maps:get(schedule_id, Receipt)))) of
                ok -> {ok, Receipt}; Error -> Error
            end;
        _ -> err(not_found)
    end;
read(Type, Options, Context, Q) ->
    Key = key(Context, maps:get(schedule_id, Q)),
    case authorize(Options, read_schedule, Context, resource(Options, Key)) of
        ok -> case loom_store:get(store(Options), workflow_schedules, Key) of
            {ok, #workflow_schedule{data = #{version := 1} = S}} ->
                case Type of
                    schedule_get -> {ok, projection(Options, S)};
                    schedule_history -> history(Options, Context, Key, S, Q)
                end;
            {ok, _} -> err(unsupported_schedule_version);
            _ -> err(not_found)
        end;
        Error -> Error
    end.

history(Options, Context, Key, S, Q) ->
    After = maps:get(after_sequence, Q), Last = maps:get(last_sequence, S),
    Through = min(Last, After + maps:get(limit, Q)),
    Entries = [public_occurrence(Options, Context, O) || N <- lists:seq(After + 1, max(After, Through)),
        {ok, #schedule_occurrence{data = #{version := 1} = O}} <-
            [loom_store:get(store(Options), schedule_occurrences, {Key, N})]],
    {ok, #{schema_version => 1, schedule_id => element(2, Key), occurrences => Entries,
        next_cursor => max(After, Through), has_more => Through < Last}}.
public_occurrence(Options, Context, O) ->
    Public = maps:without([version, context, submission, trigger_command, expired_workflow_id], O),
    case maps:get(workflow_id, O, null) of
        null -> Public;
        Id -> case authorize(Options, read, Context, #{workflow_id => Id}) of
            ok -> Public;
            _ -> Public#{workflow_id => null, workflow_withheld => true}
        end
    end.

projection(Options, S) ->
    C = maps:get(template, S), D = maps:get(definition, C),
    (maps:with([revision, enabled, last_sequence, created_at_unix_ms], S))#{schema_version => 1,
        instance_id => maps:get(instance_id, Options), scope => maps:get(scope, maps:get(context, S)),
        schedule_id => maps:get(schedule_id, C), name => maps:get(name, D),
        definition_version => maps:get(definition_version, D), policy_version => maps:get(policy_version, D),
        owner_actor_id => actor(maps:get(context, S)), next_due_unix_ms => maps:get(next_due, S),
        pending_sequence => maps:get(pending, S), buffered_sequence => maps:get(buffered, S, null),
        interval_ms => maps:get(interval_ms, C, null),
        cron => maps:get(cron, C, null), once => maps:get(once, C, false),
        start_at_unix_ms => maps:get(start_at_unix_ms, C), timezone => maps:get(timezone, C),
        timezone_database => maps:get(version, maps:get(timezone_rules, S, #{version => <<"UTC">>})),
        dst_gap => skip, dst_fold => both,
        overlap => maps:get(overlap,C,allow),
        backfill => [#{command_id => Id, queued_slots => length(Slots), total_slots => Total,
            next_slot_unix_ms => case Slots of [Next | _] -> Next; [] -> null end}
            || #{command_id := Id, slots := Slots, total := Total} <- maps:get(backfill, S, [])],
        misfire => maps:get(misfire, C), misfire_grace_ms => maps:get(misfire_grace_ms, C)}.

run_due(Registry, Options) -> run_due(Registry, Options, utc_ms()).

%% Explicit clock for deterministic coordinator qualification.
run_due(Registry, Options, Now) ->
    Rows = schedules(Options),
    Due = lists:sort([Key || #workflow_schedule{id = Key, data = #{version := 1} = S} <- Rows,
        maps:get(pending, S) =/= null orelse maps:get(backfill, S, []) =/= [] orelse
            maps:get(buffered, S, null) =/= null orelse (maps:get(enabled, S) andalso
            is_integer(maps:get(next_due, S)) andalso maps:get(next_due, S) =< Now)]),
    %% Round-robin discovery prevents unavailable submissions from starving other
    %% schedules. This cursor is only a fairness hint; all work identity is durable.
    CursorKey = {?MODULE, maps:get(instance_id, Options)},
    Previous = erlang:get(CursorKey),
    Ordered = [K || K <- Due, K > Previous] ++ [K || K <- Due, K =< Previous],
    Batch = lists:sublist(Ordered, 16),
    lists:foreach(fun(Key) ->
        claim_due(Options, Key, Now),
        cancel_previous(Registry, Options, Key),
        release_buffered(Options, Key),
        finish_pending(Registry, Options, Key),
        backfill(Registry, Options, Key, ?BACKFILL_PER_PASS)
    end, Batch),
    case Batch of [] -> ok; _ -> erlang:put(CursorKey, lists:last(Batch)), ok end.

claim_due(Options, Key, Now) ->
    Store = store(Options),
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, workflow_schedules, Key) of
            {ok, #workflow_schedule{data = #{version := 1, pending := null, enabled := true,
                    last_sequence := N} = S}} when N < ?MAX ->
                case loom_schedule_time:due(S, Now) of
                    not_due -> ok;
                    Plan0 ->
                        Policy = policy(S),
                        Plan = case {overlap(Options, S), Policy, maps:get(status, Plan0)} of
                            {true, forbid, _} -> Plan0#{status => skipped, reason => overlap};
                            {true, _, pending} -> Plan0#{status => buffered};
                            _ -> Plan0
                        end,
                        Occ = occurrence(Options, S, maps:get(context, S),
                            {scheduled, maps:get(scheduled_for_unix_ms, Plan)},
                            (maps:remove(next_due, Plan))#{kind => scheduled}),
                        Next = maps:get(next_due, Plan),
                        S1 = S#{next_due => Next, enabled => Next =/= null},
                        Updated = case maps:get(status, Occ) of
                            buffered -> buffer(Options, Key, S1, Occ, Policy);
                            _ -> save_occurrence(Options, S1, Occ)
                        end,
                        put_schedule(Store, Key, Updated)
                end;
            _ -> ok
        end
    end).

%% Keep one occurrence waiting for the previous run; a waiting one it replaces
%% is recorded skipped. Under cancel_other, ask for the previous run's cancellation.
buffer(Options, Key, S, Occ, Policy) ->
    Store = store(Options), N = maps:get(sequence, Occ),
    case maps:get(buffered, S, null) of
        null -> ok;
        Old ->
            {ok, #schedule_occurrence{data = O}} = loom_store:get(Store, schedule_occurrences, {Key, Old}),
            ok = loom_store:put(Store, schedule_occurrences, #schedule_occurrence{id = {Key, Old},
                data = O#{status => skipped, reason => superseded, superseded_by => N,
                    finished_at_unix_ms => utc_ms()}})
    end,
    ok = loom_store:put(Store, schedule_occurrences, #schedule_occurrence{id = {Key, N}, data = Occ}),
    Cancel = case Policy of cancel_other -> maps:get(last_workflow_id, S); _ -> null end,
    S#{last_sequence => N, buffered => N, cancel_previous => Cancel}.

%% Pausing a schedule drops the occurrence waiting for the previous run: a
%% paused schedule starts nothing on its own.
drop_buffered(Options, Context, #{enabled := false}, #{buffered := N} = S) when is_integer(N) ->
    Store = store(Options), Key = key(Context, maps:get(schedule_id, maps:get(template, S))),
    {ok, #schedule_occurrence{data = O}} = loom_store:get(Store, schedule_occurrences, {Key, N}),
    ok = loom_store:put(Store, schedule_occurrences, #schedule_occurrence{id = {Key, N},
        data = O#{status => skipped, reason => paused, finished_at_unix_ms => utc_ms()}}),
    S#{buffered => null, cancel_previous => null};
drop_buffered(_, _, _, S) -> S.

%% Ask once per pass, idempotently, for the previous run to stop. A suspended one
%% would wait for an operator for good: it is cancelled too once its effects are known.
cancel_previous(Registry, Options, Key) ->
    Store = store(Options),
    case loom_store:get(Store, workflow_schedules, Key) of
        {ok, #workflow_schedule{data = #{cancel_previous := Id, buffered := N} = S}} when is_binary(Id) ->
            case loom_store:get(Store, projects, Id) of
                {ok, P = #project{status = Status}} when Status =:= active; Status =:= held; Status =:= suspended ->
                    Context = maps:get(context, S), Revision = maps:get(revision, loom_workflow:metadata(P)),
                    case authorize(Options, cancel, Context, #{workflow_id => Id}) of
                        ok ->
                            Cancel = #{schema_version => 1, workflow_id => Id,
                                command_id => <<"schedule-cancel-", (integer_to_binary(N))/binary, "-",
                                    (integer_to_binary(Revision))/binary>>,
                                reason => <<"schedule_overlap: a newer occurrence is due">>},
                            _ = loom_control:deliver(cancel, Registry, Options, Context, Cancel),
                            ok;
                        _ -> ok
                    end;
                _ -> ok
            end;
        _ -> ok
    end.

%% A waiting occurrence becomes the pending one once the previous run finished.
release_buffered(Options, Key) ->
    Store = store(Options),
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, workflow_schedules, Key) of
            {ok, #workflow_schedule{data = #{version := 1, pending := null, buffered := N} = S}} when is_integer(N) ->
                case overlap(Options, S) of
                    true -> ok;
                    false ->
                        {ok, #schedule_occurrence{data = O}} = loom_store:get(Store, schedule_occurrences, {Key, N}),
                        Released = case maps:get(cancel_previous, S, null) of
                            null -> O#{status => pending, released_at_unix_ms => utc_ms()};
                            Id -> O#{status => pending, released_at_unix_ms => utc_ms(), cancelled_workflow_id => Id}
                        end,
                        ok = loom_store:put(Store, schedule_occurrences, #schedule_occurrence{id = {Key, N}, data = Released}),
                        put_schedule(Store, Key, S#{pending => N, buffered => null, cancel_previous => null})
                end;
            _ -> ok
        end
    end).

%% Start up to N queued backfill slots, one occurrence at a time.
backfill(_, _, _, 0) -> ok;
backfill(Registry, Options, Key, N) ->
    case claim_backfill(Options, Key) of
        claimed -> finish_pending(Registry, Options, Key), backfill(Registry, Options, Key, N - 1);
        none -> ok
    end.

claim_backfill(Options, Key) ->
    Store = store(Options),
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, workflow_schedules, Key) of
            {ok, #workflow_schedule{data = #{version := 1, pending := null, last_sequence := N,
                    backfill := [#{command_id := Command, slots := [Slot | Rest]} = Entry | Queue]} = S}} when N < ?MAX ->
                %% With overlap forbidden a slot waits for the previous run.
                case overlap(Options, S) of
                    true -> none;
                    false ->
                        Occ = occurrence(Options, S, maps:get(context, S), {backfill, Command, Slot},
                            #{kind => backfill, status => pending, first_due_unix_ms => Slot,
                              scheduled_for_unix_ms => Slot, missed_count => 0, backfill_command_id => Command}),
                        Remaining = case Rest of [] -> Queue; _ -> [Entry#{slots => Rest} | Queue] end,
                        put_schedule(Store, Key, save_occurrence(Options, S#{backfill => Remaining}, Occ)),
                        claimed
                end;
            _ -> none
        end
    end).

occurrence(Options, S, Context, Identity, Extra) ->
    C = maps:get(template, S), Scope = maps:get(scope, Context), Id = maps:get(schedule_id, C),
    Hash = binary:encode_hex(crypto:hash(sha256, term_to_binary(
        {maps:get(instance_id, Options), Scope, Id, Identity}, [deterministic])), lowercase),
    OccurrenceId = <<"occ-", Hash/binary>>,
    Submission = #{schema_version => 1, command_id => OccurrenceId, host_run_id => OccurrenceId,
        definition => maps:get(definition, C), input => maps:get(input, C)},
    maps:merge(#{version => 1, occurrence_id => OccurrenceId, schedule_id => Id,
        sequence => maps:get(last_sequence, S) + 1, schedule_revision => maps:get(revision, S),
        actor_id => actor(Context), context => Context, submission => Submission,
        workflow_id => null, recorded_at_unix_ms => utc_ms()}, Extra).

save_occurrence(Options, S, O) ->
    Key = key(maps:get(context, S), maps:get(schedule_id, maps:get(template, S))), N = maps:get(sequence, O),
    ok = loom_store:put(store(Options), schedule_occurrences, #schedule_occurrence{id = {Key, N}, data = O}),
    S#{last_sequence => N, pending => case maps:get(status, O) of pending -> N; _ -> null end}.

finish_pending(Registry, Options, Key) ->
    Store = store(Options),
    {ok, #workflow_schedule{data = S}} = loom_store:get(Store, workflow_schedules, Key),
    case maps:get(pending, S) of
        null -> ok;
        N ->
            {ok, #schedule_occurrence{data = #{version := 1, status := pending} = O}} =
                loom_store:get(Store, schedule_occurrences, {Key, N}),
            Context = maps:get(context, O), Submission = maps:get(submission, O),
            Id = loom_workflow:id(maps:get(instance_id, Options), maps:get(scope, Context), maps:get(command_id, Submission)),
            %% An earlier submission may have committed before this owner's death.
            %% Observing it must neither need new submit authority nor restart it.
            Result = case loom_store:get(Store, projects, Id) of
                {ok, Project} ->
                    {ok, Digest} = loom_protocol:digest(submission, Submission),
                    case loom_workflow:metadata(Project) of
                        #{digest := Digest} -> {ok, #{workflow_id => Id}};
                        _ -> err(idempotency_conflict)
                    end;
                {error, not_found} -> case occurrence_authority(Options, Key, O) of
                    ok -> loom_control:submit_scheduled(Registry, Options#{schedule => slot(Key, O)}, Context, Submission);
                    Error -> Error
                end
            end,
            case Result of
                {error, #{code := unavailable}} -> ok; % retain exact intent for the next discovery pass
                _ -> finish(Store, Key, N, Result)
            end
    end.

%% The slot a run serves, recorded on the run.
slot({_, Id}, O) ->
    Base = #{schedule_id => Id, occurrence_id => maps:get(occurrence_id, O), kind => maps:get(kind, O)},
    case maps:get(scheduled_for_unix_ms, O, null) of
        null -> Base;
        At -> Base#{scheduled_for_unix_ms => At}
    end.

occurrence_authority(Options, Key, O) ->
    {Action, Resource} = case maps:get(kind, O) of
        Kind when Kind =:= scheduled; Kind =:= backfill ->
            {run_schedule, (resource(Options, Key))#{submission => maps:get(submission, O)}};
        manual -> {trigger_schedule, (resource(Options, Key))#{command => maps:get(trigger_command, O), action => trigger_schedule}}
    end,
    authorize(Options, Action, maps:get(context, O), Resource).

finish(Store, Key, N, Result) ->
    loom_store:transaction(Store, fun() ->
        {ok, #workflow_schedule{data = #{pending := N} = S}} = loom_store:get(Store, workflow_schedules, Key),
        {ok, #schedule_occurrence{data = O}} = loom_store:get(Store, schedule_occurrences, {Key, N}),
        Outcome = case Result of
            {ok, #{workflow_id := Id}} -> #{status => accepted, workflow_id => Id};
            {error, #{code := Code}} -> #{status => blocked, reason => Code}
        end,
        ok = loom_store:put(Store, schedule_occurrences, #schedule_occurrence{id = {Key, N},
            data = maps:merge(O#{finished_at_unix_ms => utc_ms()}, Outcome)}),
        Next = case Result of {ok,#{workflow_id:=WorkflowId}}->S#{last_workflow_id=>WorkflowId};_->S end,
        put_schedule(Store, Key, Next#{pending => null})
    end).

%% Called under the same writer transaction as occurrence admission. Suspended
%% or missing history cannot prove cleanup and therefore prevents overlap.
overlap(Options,S)->
    case {policy(S),maps:get(last_workflow_id,S,none)} of
        {Policy,Id} when Policy=/=allow, Id=/=none->
            case loom_store:get(store(Options),projects,Id) of
                {ok,#project{status=Status}}->not lists:member(Status,[completed,failed,cancelled,rejected]);
                _->true
            end;
        _->false
    end.

policy(S) -> maps:get(overlap, maps:get(template, S), allow).

action(trigger_schedule) -> trigger_schedule;
action(_) -> manage_schedules.
resource(Options, {Scope, Id}) -> #{instance_id => maps:get(instance_id, Options), scope => Scope, schedule_id => Id}.
key(Context, Id) -> {maps:get(scope, Context), Id}.
actor(Context) -> maps:get(id, maps:get(actor, Context)).
store(Options) -> loom_services:store(Options).
put_schedule(Store, Key, S) -> loom_store:put(Store, workflow_schedules, #workflow_schedule{id = Key, data = S}).
authorize(Options, Action, Context, Resource) -> loom_authorization:check(Options, Action, Context, Resource).
err(Code) -> loom_workflow:error_result(Code).
utc_ms() -> loom_clock:now_ms().
