%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Bounded, explicit fan-out through existing control commands. No scheduler
%% or automatic restart dispatch. Receipts bridge interrupted calls.
%%
%% A selected batch (`select`) acts on the runs a search finds: the run list
%% filters (loom_query) choose, newest first, the first `limit` runs whose
%% status the operation applies to, and they are fixed when the command is
%% first accepted. Each item is the ordinary single-run command, with the run's
%% current revision; `preview` answers what a batch would act on.
%%
%% Bad-deploy recovery (`recover_build`) is the one batch whose targets Loom
%% chooses: the finished runs the bad worker build touched (or the named runs),
%% fixed when the command is first accepted, each with the steps that build
%% touched: those it ran an attempt of, and those that started a child run it
%% touched. A child is recovered through its top run, whose step starts it again:
%% rewound on its own it would be a run nobody waits for. Each run is rewound
%% (loom_rewind) from its first such step, also rerunning every other one and
%% what depends on them, on the current build, with a fresh journal by default
%% so nothing the bad build recorded is reused.
%%
%% A run is recovered from a build once: the rewind's command ID derives from the
%% scope, the build and the run, so concurrent or later commands never repeat its
%% work, and a command with more runs to recover than its `limit` is followed by
%% another that takes the next ones. Chosen runs that cannot be rewound are
%% reported without using up the limit. Calling a command again continues a
%% batch that ran out of time.
-module(loom_bulk).
-include_lib("loom_store/include/loom_store.hrl").
-export([cancel/3, retry/3, result/3, recover_build/3, select/3, preview/3]).

cancel(Instance, Context, Command) -> command(cancel, Instance, Context, Command).
retry(Instance, Context, Command) -> command(retry, Instance, Context, Command).

recover_build(Instance, Context, Command) ->
    case loom_workflow:boundary(recover_build, Context, Command) of
        ok ->
            Options = loom_instance:options(Instance),
            case loom_authorization:check(Options, recover_build, Context, Command) of
                ok ->
                    Store = loom_services:store(Options),
                    Known = loom_store:get(Store, bulk_commands, key(Context, maps:get(command_id, Command))),
                    %% A batch with nothing left to rewind answers whatever build is current now.
                    case settled(Known) orelse good_build(Options, Context, Command) of
                        Ready when Ready =:= true; Ready =:= ok ->
                            %% Targets are chosen by reads outside the batch's
                            %% transaction, and only for a new batch. A failed read
                            %% raises: nothing is fixed from part of the runs.
                            Chosen = case Known of
                                {ok, _} -> {[], #{}};
                                _ -> choose(Options, Context, Command)
                            end,
                            case bind(Store, Context, recover_build, Command, fun() -> Chosen end) of
                                {ok, Batch} -> drive(Instance, Options, Context, Batch);
                                Error -> Error
                            end;
                        Error -> Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end.

settled({ok, #bulk_command{data = #{outcomes := Outcomes, command := #{targets := Targets}}}}) ->
    map_size(Outcomes) =:= length(Targets);
settled(_) -> false.

%% A rewound run must not reach the bad build again: not as the current build,
%% not through a ramp, and not because without a current build any worker may
%% claim its steps.
good_build(Options, Context, #{bad_build := Bad}) ->
    Scope = maps:get(scope, Context),
    case {loom_worker_build:current(Options, Scope), loom_worker_build:ramping(Options, Scope)} of
        {Bad, _} -> loom_workflow:error_result(bad_build_is_current);
        {_, Bad} -> loom_workflow:error_result(bad_build_is_ramping);
        {null, _} -> loom_workflow:error_result(current_build_required);
        _ -> ok
    end.

select(Instance, Context, Command) ->
    case loom_workflow:boundary(bulk_select, Context, Command) of
        ok ->
            case check_select(Command) of
                ok ->
                    Options = loom_instance:options(Instance),
                    case loom_authorization:check(Options, bulk_select, Context, Command) of
                        ok ->
                            Store = loom_services:store(Options),
                            Operation = {select, maps:get(operation, Command)},
                            %% Like build recovery, the search runs outside the
                            %% batch's transaction, and only for a new batch.
                            Chosen = case loom_store:get(Store, bulk_commands, key(Context, maps:get(command_id, Command))) of
                                {ok, _} -> {[], #{}};
                                _ -> selected_targets(Instance, Options, Context, Command)
                            end,
                            case Chosen of
                                {error, _} = Error -> Error;
                                _ ->
                                    case bind(Store, Context, Operation, Command, fun() -> Chosen end) of
                                        {ok, Batch} -> drive(Instance, Options, Context, Batch);
                                        Error -> Error
                                    end
                            end;
                        Error -> Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end.

%% How many runs the selection matches, how many of them the operation applies
%% to by status, and the first of those (newest first). Needs list authority.
preview(Instance, Context, Query) ->
    case loom_workflow:boundary(bulk_preview, Context, Query) of
        ok ->
            case check_selection(maps:get(selection, Query)) of
                ok ->
                    Operation = maps:get(operation, Query), Limit = maps:get(limit, Query, 100),
                    Selection = maps:get(selection, Query),
                    case loom_query:list(Instance, Context, Selection#{schema_version => 1, after_id => <<>>, limit => 1}) of
                        {ok, #{aggregate := #{total := Total, by_status := By, as_of_unix_ms := AsOf}}} ->
                            Eligible = lists:sum([maps:get(S, By, 0) || S <- eligible(Operation)]),
                            case matching(Instance, Context, Selection, Operation, min(20, Limit)) of
                                {ok, Sample} ->
                                    {ok, #{schema_version => 1, operation => Operation, matched => Total,
                                        eligible => Eligible, selected => min(Eligible, Limit), limit => Limit,
                                        by_status => By, as_of_unix_ms => AsOf,
                                        sample => [maps:with([workflow_id, name, status, created_at_unix_ms, tags], S)
                                            || S <- Sample]}};
                                Error -> Error
                            end;
                        {error, _} = Error -> Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end.

%% An operation's own fields only, and a message needs its value.
check_select(Command) ->
    Operation = maps:get(operation, Command),
    Extra = [F || F <- [step_id, journal], maps:is_key(F, Command), Operation =/= rewind]
        ++ [value || maps:is_key(value, Command), Operation =/= message],
    case {check_selection(maps:get(selection, Command)), Extra, Operation =:= message andalso not maps:is_key(value, Command)} of
        {ok, [], false} -> ok;
        {ok, [], true} -> loom_workflow:error_result(value_required);
        {ok, _, _} -> loom_workflow:error_result(option_not_allowed);
        {Error, _, _} -> Error
    end.

%% A selection names at least one filter: never every run by omission.
check_selection(Selection) ->
    case map_size(maps:without([scan_limit], Selection)) of
        0 -> loom_workflow:error_result(empty_selection);
        _ -> ok
    end.

%% The run statuses each operation applies to.
eligible(cancel) -> [running, waiting_for_approval, paused, suspended, held];
eligible(pause) -> [running, waiting_for_approval];
eligible(unpause) -> [paused];
eligible(resume) -> [suspended];
eligible(retry) -> [suspended];
eligible(rewind) -> [completed, failed, cancelled, rejected];
eligible(message) -> [running, waiting_for_approval, paused].

selected_targets(Instance, Options, Context, Command) ->
    Operation = maps:get(operation, Command),
    case matching(Instance, Context, maps:get(selection, Command), Operation, maps:get(limit, Command, 100)) of
        {ok, Runs} ->
            Ids = [maps:get(workflow_id, R) || R <- Runs],
            case {Operation, maps:find(step_id, Command)} of
                {rewind, {ok, Step}} -> {[#{workflow_id => Id, step_id => Step} || Id <- Ids], #{}};
                {rewind, error} ->
                    Store = loom_services:store(Options),
                    Found = [{Id, unfinished_step(Options, Context, Store, Id)} || Id <- Ids],
                    {[#{workflow_id => Id, step_id => S} || {Id, {ok, S}} <- Found],
                     maps:from_list([{Id, #{status => rejected, code => Code}} || {Id, {skip, Code}} <- Found])};
                _ -> {[#{workflow_id => Id} || Id <- Ids], #{}}
            end;
        Error -> Error
    end.

%% Up to `Limit` matching run summaries the operation applies to, newest first.
matching(Instance, Context, Selection, Operation, Limit) ->
    Eligible = eligible(Operation),
    case maps:find(status, Selection) of
        {ok, Status} ->
            case lists:member(Status, Eligible) of
                true -> matching(Instance, Context, Selection, Eligible, Limit, <<>>, []);
                false -> {ok, []}
            end;
        error ->
            Narrowed = case Eligible of [Only] -> Selection#{status => Only}; _ -> Selection end,
            matching(Instance, Context, Narrowed, Eligible, Limit, <<>>, [])
    end.

matching(_, _, _, _, Left, _, Acc) when Left =< 0 -> {ok, lists:reverse(Acc)};
matching(Instance, Context, Selection, Eligible, Left, Cursor, Acc) ->
    Query = Selection#{schema_version => 1, after_id => <<>>, limit => 100, order => created_desc, cursor => Cursor},
    case loom_query:list(Instance, Context, Query) of
        {ok, #{workflows := Page, has_more := More, next_cursor := Next}} ->
            Runs = lists:sublist([W || W <- Page, lists:member(maps:get(status, W), Eligible)], Left),
            Found = lists:reverse(Runs, Acc),
            case More andalso Page =/= [] of
                true -> matching(Instance, Context, Selection, Eligible, Left - length(Runs), Next, Found);
                false -> {ok, lists:reverse(Found)}
            end;
        {error, _} = Error -> Error
    end.

%% A rewind without a step starts from the run's first step, in definition
%% order, that did not complete.
unfinished_step(Options, Context, Store, Id) ->
    case loom_workflow:lookup(Options, Context, Id) of
        {ok, P} ->
            W = loom_workflow:metadata(P),
            Roles = maps:get(loop_steps, W, #{}),
            Owner = fun(Expanded) -> maps:get(loop_id, maps:get(Expanded, Roles, #{}), Expanded) end,
            Steps = maps:from_list([{TaskId, Owner(StepId)} || {StepId, TaskId} <- maps:to_list(maps:get(task_ids, W))]),
            Unfinished = [maps:get(T#task.id, Steps) || T <- loom_store:workflow_records(Store, tasks, P#project.id),
                maps:is_key(T#task.id, Steps), T#task.status =/= completed, T#task.status =/= skipped],
            case [S || #{id := S} <- maps:get(steps, maps:get(definition, W)), lists:member(S, Unfinished)] of
                [First | _] -> {ok, First};
                [] -> {skip, no_unfinished_step}
            end;
        _ -> {skip, not_found}
    end.

%% {Targets, Settled}: each target `#{workflow_id, step_id, rerun_steps}`, and
%% the outcomes of runs found but not recoverable.
choose(Options, Context, #{workflow_ids := Ids} = Command) ->
    Store = loom_services:store(Options),
    Found = [{Id, named(Options, Context, Store, Id, Command)} || Id <- lists:usort(Ids)],
    {[T || {_, {target, T}} <- Found],
     maps:from_list([{Id, Outcome} || {Id, {rejected, Outcome}} <- Found])};
choose(Options, Context, Command) ->
    touched(Options, Context, loom_services:store(Options), Command, first, [], #{}).

%% A run the caller named: always answered, with what to do instead when it
%% cannot be recovered itself.
named(Options, Context, Store, Id, #{bad_build := Bad} = Command) ->
    case loom_workflow:lookup(Options, Context, Id) of
        {ok, P} ->
            Statuses = maps:get(statuses, Command, [failed]),
            Recovery = recovery_run(Options, Context, Bad, Id),
            case {top(Store, P), loom_store:existing_runs(Store, [Recovery])} of
                {Top, _} when Top =/= Id -> {rejected, (rejected(recover_parent_run))#{parent_workflow_id => Top}};
                {_, [Recovery]} -> {rejected, (rejected(already_recovered))#{recovered_as => Recovery}};
                _ ->
                    case {lists:member(P#project.status, [completed, failed, cancelled, rejected]),
                            lists:member(P#project.status, Statuses)} of
                        {false, _} -> {rejected, rejected(run_not_finished)};
                        {true, false} -> {rejected, rejected(status_not_selected)};
                        {true, true} ->
                            case bad_steps(P, Store, Bad) of
                                none -> {rejected, rejected(no_attempt_on_build)};
                                Target -> {target, Target}
                            end
                    end
            end;
        _ -> {rejected, rejected(not_found)}
    end.

rejected(Code) -> #{status => rejected, code => Code}.

top(Store, P) ->
    case maps:find(orchestrated_parent, loom_workflow:metadata(P)) of
        {ok, Id} -> {ok, Parent} = loom_store:get(Store, projects, Id), top(Store, Parent);
        error -> P#project.id
    end.

%% The runs the build touched, newest first, until `limit` can be recovered.
%% Those it already was recovered from, or that a recovered run starts again,
%% are passed over; at most `limit` that cannot be rewound are reported.
touched(Options, Context, Store, Command, After, Targets, Settled) ->
    #{bad_build := Bad} = Command, Limit = maps:get(limit, Command, 50),
    Page = loom_store:build_runs(Store, maps:get(scope, Context), Bad, maps:get(statuses, Command, [failed]), After, 200),
    Recoveries = [{Id, recovery_run(Options, Context, Bad, Id)} || {_, Id} <- Page],
    Done = loom_store:existing_runs(Store, [R || {_, R} <- Recoveries]),
    {Targets1, Settled1} = take(Options, Context, Store, Command, Limit,
        [Id || {Id, R} <- Recoveries, not lists:member(R, Done)], Targets, Settled),
    case length(Page) < 200 orelse length(Targets1) >= Limit of
        true -> {lists:reverse(Targets1), Settled1};
        false -> touched(Options, Context, Store, Command, lists:last(Page), Targets1, Settled1)
    end.

take(_, _, _, _, _, [], Targets, Settled) -> {Targets, Settled};
take(_, _, _, _, Limit, _, Targets, Settled) when length(Targets) >= Limit -> {Targets, Settled};
take(Options, Context, Store, Command, Limit, [Id | Rest], Targets, Settled) ->
    {Targets1, Settled1} = case recoverable(Options, Context, Store, Id, Command) of
        {target, Target} -> {[Target | Targets], Settled};
        {rejected, Outcome} when map_size(Settled) < Limit -> {Targets, Settled#{Id => Outcome}};
        _ -> {Targets, Settled}
    end,
    take(Options, Context, Store, Command, Limit, Rest, Targets1, Settled1).

recoverable(Options, Context, Store, Id, #{bad_build := Bad} = Command) ->
    case loom_workflow:lookup(Options, Context, Id) of
        {ok, P} ->
            case loom_authorization:check(Options, read, Context, #{workflow_id => Id}) =:= ok
                    andalso not restarted(Store, P, Command) andalso bad_steps(P, Store, Bad) of
                #{step_id := Step, rerun_steps := Also} = Target ->
                    case loom_rewind:plan(P, Step, maps:get(journal, Command, fresh), Store, Also) of
                        {ok, _} -> {target, Target};
                        {error, #{code := Code}} -> {rejected, rejected(Code)}
                    end;
                _ -> skip
            end;
        _ -> skip
    end.

%% Whether recovering an earlier run of a continue-as-new chain starts this one
%% again: the command covers that run and reruns the step that continued it.
restarted(Store, P, #{bad_build := Bad} = Command) ->
    case maps:find(continued_from, loom_workflow:metadata(P)) of
        error -> false;
        {ok, Id} ->
            case loom_store:get(Store, projects, Id) of
                {ok, Earlier} ->
                    (lists:member(Earlier#project.status, maps:get(statuses, Command, [failed]))
                        andalso reruns(Store, Earlier, Bad, P#project.id))
                    orelse restarted(Store, Earlier, Command);
                _ -> false
            end
    end.

reruns(Store, P, Bad, Next) ->
    case top(Store, P) =:= P#project.id andalso bad_steps(P, Store, Bad) of
        #{step_id := Step, rerun_steps := Also} ->
            Steps = source_steps(P),
            Continued = [maps:get(T#task.id, Steps) || T <- loom_store:workflow_records(Store, tasks, P#project.id),
                is_map_key(T#task.id, Steps), continued_as(loom_workflow:output(T)) =:= Next],
            case loom_rewind:plan(P, Step, fresh, Store, Also) of
                {ok, #{rerun := Rerun}} -> Continued -- Rerun =:= [] andalso Continued =/= [];
                _ -> false
            end;
        _ -> false
    end.

continued_as(#{<<"continued_as">> := Next}) -> Next;
continued_as(_) -> none.

%% The source step each task belongs to: a loop's iterations are the loop's.
source_steps(P) ->
    W = loom_workflow:metadata(P),
    Roles = maps:get(loop_steps, W, #{}),
    maps:from_list([{TaskId, maps:get(loop_id, maps:get(StepId, Roles, #{}), StepId)}
        || {StepId, TaskId} <- maps:to_list(maps:get(task_ids, W))]).

%% The source steps the build touched, by its own attempts or in a child run the
%% step started, earliest first; or none.
bad_steps(P, Store, Bad) ->
    Steps = source_steps(P), Ids = maps:get(task_ids, loom_workflow:metadata(P)),
    Own = [{case Started of undefined -> Queued; _ -> Started end, maps:get(Task, Steps)}
        || E = #execution{task_id = Task, started_at = Started, queued_at = Queued}
                <- loom_store:workflow_records(Store, executions, P#project.id),
           loom_pg_records:claimed_build(E) =:= Bad, is_map_key(Task, Steps)],
    Below = [{maps:get(created_at, W), maps:get(maps:get(Step, Ids), Steps)}
        || Child <- loom_store:workflow_projects(Store, loom_store:build_children(Store, P#project.id, Bad)),
           #{orchestrated_step := Step} = W <- [loom_workflow:metadata(Child)], is_map_key(Step, Ids)],
    case lists:sort(Own ++ Below) of
        [] -> none;
        [{_, First} | _] = Ran ->
            #{workflow_id => P#project.id, step_id => First, rerun_steps => lists:usort([S || {_, S} <- Ran])}
    end.

%% The run that recovering `Id` from the build starts.
recovery_run(Options, Context, Bad, Id) ->
    Scope = maps:get(scope, Context),
    loom_workflow:id(maps:get(instance_id, Options), Scope, recovery_id(Scope, Bad, Id)).
recovery_id(Scope, Bad, Id) -> <<"recover-", (hash({Scope, Bad, Id}))/binary>>.

command(Operation, Instance, Context, Command0) ->
    Action = action(Operation),
    case loom_workflow:boundary(Action, Context, Command0) of
        ok ->
            Command = Command0#{targets => lists:sort(maps:get(targets, Command0))},
            Options = loom_instance:options(Instance),
            case loom_authorization:check(Options, Action, Context, Command) of
                ok ->
                    Store = loom_services:store(Options),
                    case bind(Store, Context, Operation, Command) of
                        {ok, Batch} -> drive(Instance, Options, Context, Batch);
                        Error -> Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end.

result(Instance, Context, Query) ->
    case loom_workflow:boundary(bulk_result, Context, Query) of
        ok ->
            Options = loom_instance:options(Instance),
            case loom_authorization:check(Options, read_bulk, Context, Query) of
                ok ->
                    Store = loom_services:store(Options),
                    case loom_store:get(Store, bulk_commands, key(Context, maps:get(command_id, Query))) of
                        {ok, Batch = #bulk_command{data = Data}} ->
                            case {maps:get(actor_id, Data, undefined) =:= actor(Context), operation(Data)} of
                                {false, _} -> loom_workflow:error_result(not_found);
                                {true, unsupported} -> loom_workflow:error_result(unsupported_bulk_version);
                                {true, _} -> view(Options, Context, Batch)
                            end;
                        _ -> loom_workflow:error_result(not_found)
                    end;
                Error -> Error
            end;
        Error -> Error
    end.

bind(Store, Context, Operation, Command) ->
    bind(Store, Context, Operation, Command, fun() -> {maps:get(targets, Command), #{}} end).

%% `Choose` gives the targets and any settled outcomes, only for a new batch.
bind(Store, Context, Operation, Command, Choose) ->
    Id = key(Context, maps:get(command_id, Command)),
    {ok, Digest} = loom_protocol:digest(action(Operation), Command), Actor = actor(Context),
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, bulk_commands, Id) of
            {ok, B = #bulk_command{data = Data}} ->
                case {maps:get(actor_id, Data, undefined), operation(Data), maps:get(digest, Data, undefined)} of
                    {Other, _, _} when Other =/= Actor -> loom_workflow:error_result(forbidden);
                    {_, unsupported, _} -> loom_workflow:error_result(unsupported_bulk_version);
                    {Actor, Operation, Digest} -> {ok, B};
                    _ -> loom_workflow:error_result(idempotency_conflict)
                end;
            {error, not_found} ->
                At = loom_clock:now_ms(),
                {Targets, Settled} = Choose(),
                B = #bulk_command{id = Id, data = (format(Operation))#{digest => Digest,
                    scope => maps:get(scope, Context), actor_id => Actor,
                    command => Command#{targets => Targets ++ [#{workflow_id => W} || W <- lists:sort(maps:keys(Settled))]},
                    created_at => At, updated_at => At, outcomes => Settled}},
                ok = loom_store:put(Store, bulk_commands, B), {ok, B}
        end
    end).

drive(Instance, Options, Context, #bulk_command{id = Id}) ->
    Store = loom_services:store(Options), Lock = {{?MODULE, Store, Id}, self()},
    %% Single local owner is the supported profile. Concurrent callers observe
    %% current progress instead of racing a definitive rejection with dispatch.
    case global:set_lock(Lock, [node()], 0) of
        false -> current_view(Options, Context, Id);
        true ->
            try
                {ok, #bulk_command{data = Data}} = loom_store:get(Store, bulk_commands, Id),
                Command = maps:get(command, Data),
                advance(Instance, Options, Context, Id, operation(Data), Command, maps:get(targets, Command),
                    erlang:monotonic_time(millisecond) + 1000),
                current_view(Options, Context, Id)
            after global:del_lock(Lock, [node()]) end
    end.

advance(_, _, _, _, _, _, [], _) -> ok;
advance(Instance, Options, Context, Id, Operation, Command, [Target | Rest], Deadline) ->
    Store = loom_services:store(Options), Workflow = maps:get(workflow_id, Target),
    {ok, #bulk_command{data = Data}} = loom_store:get(Store, bulk_commands, Id),
    case maps:is_key(Workflow, maps:get(outcomes, Data)) of
        true -> advance(Instance, Options, Context, Id, Operation, Command, Rest, Deadline);
        false ->
            case erlang:monotonic_time(millisecond) < Deadline andalso
                loom_authorization:check(Options, action(Operation), Context, Command) =:= ok of
                false -> ok;
                true ->
                    Item = item(Operation, item_id(Data, Id, Workflow), Workflow, Target, Command),
                    %% Timeouts/exits are not proof that a command failed. The
                    %% exact same item ID recovers an already committed receipt.
                    Outcome = try dispatch(Operation, Instance, Context, Item) of
                        {ok, Receipt} -> #{status => accepted, receipt => Receipt};
                        {error, #{code := unavailable}} -> pending;
                        {error, #{code := Code}} -> #{status => rejected, code => Code}
                    catch _:_ -> pending end,
                    case Outcome of
                        pending -> ok;
                        _ ->
                            save(Store, Id, Workflow, Outcome),
                            advance(Instance, Options, Context, Id, Operation, Command, Rest, Deadline)
                    end
            end
    end.

save(Store, Id, Workflow, Outcome) ->
    loom_store:transaction(Store, fun() ->
        {ok, B = #bulk_command{data = D}} = loom_store:get(Store, bulk_commands, Id),
        Outcomes = maps:get(outcomes, D),
        ok = loom_store:put(Store, bulk_commands, B#bulk_command{data = D#{
            outcomes => Outcomes#{Workflow => Outcome}, updated_at => loom_clock:now_ms()}})
    end).

current_view(Options, Context, Id) ->
    {ok, Batch} = loom_store:get(loom_services:store(Options), bulk_commands, Id),
    view(Options, Context, Batch).

view(Options, Context, #bulk_command{data = D}) ->
    C = maps:get(command, D), Outcomes = maps:get(outcomes, D), Targets = maps:get(targets, C),
    Rows = [maps:merge(T, visible(Options, Context, T,
        maps:get(maps:get(workflow_id, T), Outcomes, #{status => pending}))) || T <- Targets],
    %% Counts describe the currently visible result, not hidden workflow outcomes.
    Counts = maps:from_list([{Status, length([R || #{status := S} = R <- Rows, S =:= Status])}
        || Status <- [accepted, rejected, pending, withheld]]),
    View = #{schema_version => 1, command_id => maps:get(command_id, C),
        status => case map_size(Outcomes) =:= length(Targets) of true -> complete; false -> pending end,
        reason => maps:get(reason, C), created_at_unix_ms => maps:get(created_at, D),
        updated_at_unix_ms => maps:get(updated_at, D), results => Rows, counts => Counts},
    case operation(D) of
        {select, Operation} -> {ok, View#{operation => Operation, selection => maps:get(selection, C),
            limit => maps:get(limit, C, 100)}};
        Operation -> {ok, View#{operation => Operation}}
    end.

visible(Options, Context, #{workflow_id := Id}, Outcome) ->
    case loom_workflow:lookup(Options, Context, Id) of
        {ok, _} ->
            case loom_authorization:check(Options, read, Context, #{workflow_id => Id}) of
                ok -> Outcome;
                _ -> #{status => withheld, code => forbidden}
            end;
        _ -> #{status => withheld, code => not_found}
    end.

%% Keep version-1 cancellation manifests and IDs byte-for-byte compatible.
%% Retry uses version 2 so cancellation-only readers fail closed on downgrade.
format(cancel) -> #{version => 1};
format(retry) -> #{version => 2, operation => retry};
%% Version 3 named each rewind after its batch; version 5 after the run.
format(recover_build) -> #{version => 5, operation => recover_build};
format({select, Operation}) -> #{version => 4, operation => select, select => Operation}.
operation(#{version := 1} = Data) ->
    case maps:get(operation, Data, cancel) of cancel -> cancel; _ -> unsupported end;
operation(#{version := 2, operation := retry}) -> retry;
operation(#{version := V, operation := recover_build}) when V =:= 3; V =:= 5 -> recover_build;
operation(#{version := 4, operation := select, select := Operation}) -> {select, Operation};
operation(_) -> unsupported.
action(cancel) -> bulk_cancel;
action(retry) -> bulk_retry;
action(recover_build) -> recover_build;
action({select, _}) -> bulk_select.
item(cancel, ItemId, _, Target, Command) ->
    Target#{schema_version => 1, command_id => ItemId, reason => maps:get(reason, Command)};
item(retry, ItemId, _, Target, _) ->
    Target#{schema_version => 1, command_id => ItemId};
item(recover_build, ItemId, Workflow, #{step_id := Step, rerun_steps := Also}, Command) ->
    {#{schema_version => 1, command_id => ItemId, workflow_id => Workflow, step_id => Step,
        journal => maps:get(journal, Command, fresh)}, Also};
item({select, Operation}, ItemId, _, Target, Command) ->
    {Operation, ItemId, Target, Command}.
dispatch(cancel, Instance, Context, Item) -> loom_control:cancel(Instance, Context, Item);
dispatch(retry, Instance, Context, Item) -> loom_control:retry(Instance, Context, Item);
dispatch(recover_build, Instance, Context, {Item, Also}) -> loom_control:rewind_with(Instance, Context, Item, Also);
dispatch({select, _}, Instance, Context, {Operation, ItemId, Target, Command}) ->
    selected(Operation, Instance, Context, ItemId, Target, Command).

%% One selected item as the ordinary single-run command.
selected(Operation, Instance, Context, ItemId, #{workflow_id := W}, Command)
        when Operation =:= pause; Operation =:= unpause ->
    loom_control:Operation(Instance, Context, #{schema_version => 1, command_id => ItemId,
        workflow_id => W, reason => maps:get(reason, Command)});
selected(message, Instance, Context, ItemId, #{workflow_id := W}, Command) ->
    loom_inbox:send(Instance, Context, #{schema_version => 1, workflow_id => W, message_id => ItemId,
        value => maps:get(value, Command)});
selected(rewind, Instance, Context, ItemId, #{workflow_id := W, step_id := Step}, Command) ->
    loom_control:rewind(Instance, Context, (maps:with([journal], Command))#{schema_version => 1,
        command_id => ItemId, workflow_id => W, step_id => Step});
selected(Operation, Instance, Context, ItemId, #{workflow_id := W}, Command) ->
    revised(Operation, Instance, Context, ItemId, W, Command, 3).

%% Cancel, resume and retry name the revision they act on: the run's current
%% one, read again if the run moved on in between. An item already recorded
%% on the run (an earlier call that timed out) returns its receipt.
revised(Operation, Instance, Context, ItemId, W, Command, Tries) ->
    Options = loom_instance:options(Instance),
    case loom_workflow:lookup(Options, Context, W) of
        {ok, P} ->
            Run = loom_workflow:metadata(P),
            case maps:find(ItemId, maps:get(commands, Run, #{})) of
                {ok, #{reply := Reply}} -> {ok, Reply};
                error ->
                    Base = #{schema_version => 1, command_id => ItemId, workflow_id => W,
                        expected_revision => maps:get(revision, Run)},
                    Item = case Operation of
                        cancel -> {ok, Base#{reason => maps:get(reason, Command)}};
                        resume -> {ok, Base};
                        retry ->
                            case maps:get(retry, loom_continuation:projection(P, Options)) of
                                #{step_id := Step, attempt_id := Attempt} when Step =/= null ->
                                    {ok, Base#{step_id => Step, attempt_id => Attempt}};
                                #{reason := Code} -> loom_workflow:error_result(Code)
                            end
                    end,
                    case Item of
                        {ok, Single} ->
                            case loom_control:Operation(Instance, Context, Single) of
                                {error, #{code := stale_revision}} when Tries > 1 ->
                                    revised(Operation, Instance, Context, ItemId, W, Command, Tries - 1);
                                Result -> Result
                            end;
                        Error -> Error
                    end
            end;
        Error -> Error
    end.

actor(Context) -> maps:get(id, maps:get(actor, Context)).
key(Context, CommandId) -> hash({maps:get(scope, Context), CommandId}).
item_id(#{version := 5, scope := Scope, command := #{bad_build := Bad}}, _, Workflow) -> recovery_id(Scope, Bad, Workflow);
item_id(_, BatchId, WorkflowId) -> <<"bulk-", (hash({BatchId, WorkflowId}))/binary>>.
hash(Value) -> binary:encode_hex(crypto:hash(sha256, term_to_binary(Value, [deterministic])), lowercase).
