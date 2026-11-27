%% Bounded, explicit fan-out through existing control commands. No scheduler,
%% filter expansion or automatic restart dispatch. Receipts bridge interrupted calls.
%%
%% Bad-deploy recovery (`recover_build`) is the one batch whose targets Loom
%% chooses: the finished runs pinned to the bad worker build (or the named
%% runs) are fixed when the command is first accepted, each with the steps that
%% build ran an attempt of. Each is rewound (loom_rewind) from its first such
%% step, also rerunning every other one and what depends on them, on the
%% current build, with a fresh journal by default so nothing the bad build
%% recorded is reused. Runs that are not finished, not in the chosen statuses,
%% or never ran on the build are reported rejected with the reason. Calling
%% the command again continues a batch that ran out of time.
-module(loom_bulk).
-include_lib("loom_store/include/loom_store.hrl").
-export([cancel/3, retry/3, result/3, recover_build/3]).

cancel(Instance, Context, Command) -> command(cancel, Instance, Context, Command).
retry(Instance, Context, Command) -> command(retry, Instance, Context, Command).

recover_build(Instance, Context, Command) ->
    case loom_workflow:boundary(recover_build, Context, Command) of
        ok ->
            Options = loom_instance:options(Instance),
            Bad = maps:get(bad_build, Command),
            case loom_authorization:check(Options, recover_build, Context, Command) of
                ok ->
                    case loom_worker_build:current(Options, maps:get(scope, Context)) of
                        Bad -> loom_workflow:error_result(bad_build_is_current);
                        _ ->
                            Store = loom_services:store(Options),
                            %% Targets are chosen by reads outside the batch's
                            %% transaction, and only for a new batch.
                            Chosen = case loom_store:get(Store, bulk_commands, key(Context, maps:get(command_id, Command))) of
                                {ok, _} -> {[], #{}};
                                _ -> choose(Instance, Options, Context, Command)
                            end,
                            case bind(Store, Context, recover_build, Command, fun() -> Chosen end) of
                                {ok, Batch} -> drive(Instance, Options, Context, Batch);
                                Error -> Error
                            end
                    end;
                Error -> Error
            end;
        Error -> Error
    end.

%% {Targets, Settled}: each target `#{workflow_id, step_id, rerun_steps}`, and
%% the outcomes of runs found but not recoverable.
choose(Instance, Options, Context, Command) ->
    Bad = maps:get(bad_build, Command),
    Statuses = maps:get(statuses, Command, [failed]),
    Limit = maps:get(limit, Command, 50),
    Ids = case maps:find(workflow_ids, Command) of
        {ok, Given} -> lists:usort(Given);
        error -> lists:usort(lists:append([pinned(Instance, Context, Bad, Status, Limit, <<>>) || Status <- Statuses]))
    end,
    Store = loom_services:store(Options),
    Found = [{Id, examine(Options, Context, Store, Id, Bad, Statuses)} || Id <- lists:sublist(Ids, Limit)],
    {[T || {_, {target, T}} <- Found],
     maps:from_list([{Id, #{status => rejected, code => Code}} || {Id, {skip, Code}} <- Found])}.

%% Runs in the scope pinned to the build, in one status, newest first.
pinned(_, _, _, _, Left, _) when Left =< 0 -> [];
pinned(Instance, Context, Bad, Status, Left, Cursor) ->
    Query = #{schema_version => 1, after_id => <<>>, limit => min(100, Left), worker_build => Bad,
        status => Status, order => created_desc, cursor => Cursor},
    case loom_query:list(Instance, Context, Query) of
        {ok, #{workflows := Page, has_more := More, next_cursor := Next}} ->
            Ids = [maps:get(workflow_id, W) || W <- Page],
            case More andalso Page =/= [] of
                true -> Ids ++ pinned(Instance, Context, Bad, Status, Left - length(Ids), Next);
                false -> Ids
            end;
        _ -> []
    end.

examine(Options, Context, Store, Id, Bad, Statuses) ->
    case loom_workflow:lookup(Options, Context, Id) of
        {ok, P} ->
            case lists:member(P#project.status, [completed, failed, cancelled, rejected]) of
                false -> {skip, run_not_finished};
                true ->
                    case lists:member(P#project.status, Statuses) of
                        false -> {skip, status_not_selected};
                        true -> bad_steps(P, Store, Bad)
                    end
            end;
        _ -> {skip, not_found}
    end.

%% The source steps with an attempt run by the build, earliest attempt first.
bad_steps(P, Store, Bad) ->
    W = loom_workflow:metadata(P),
    Roles = maps:get(loop_steps, W, #{}),
    Owner = fun(Expanded) -> maps:get(loop_id, maps:get(Expanded, Roles, #{}), Expanded) end,
    Steps = maps:from_list([{TaskId, Owner(StepId)} || {StepId, TaskId} <- maps:to_list(maps:get(task_ids, W))]),
    Ran = lists:sort([{case Started of undefined -> Queued; _ -> Started end, maps:get(Task, Steps)}
        || #execution{task_id = Task, started_at = Started, queued_at = Queued,
                result = #{remote_worker := #{worker_build := Build}}} <- loom_store:workflow_records(Store, executions, P#project.id),
           Build =:= Bad, maps:is_key(Task, Steps)]),
    case Ran of
        [] -> {skip, no_attempt_on_build};
        [{_, First} | _] ->
            Rerun = lists:usort([S || {_, S} <- Ran]),
            {target, #{workflow_id => P#project.id, step_id => First, rerun_steps => Rerun}}
    end.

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
                    Item = item(Operation, Id, Workflow, Target, Command),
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
    {ok, #{schema_version => 1, command_id => maps:get(command_id, C), operation => operation(D),
        status => case map_size(Outcomes) =:= length(Targets) of true -> complete; false -> pending end,
        reason => maps:get(reason, C), created_at_unix_ms => maps:get(created_at, D),
        updated_at_unix_ms => maps:get(updated_at, D), results => Rows, counts => Counts}}.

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
format(recover_build) -> #{version => 3, operation => recover_build}.
operation(#{version := 1} = Data) ->
    case maps:get(operation, Data, cancel) of cancel -> cancel; _ -> unsupported end;
operation(#{version := 2, operation := retry}) -> retry;
operation(#{version := 3, operation := recover_build}) -> recover_build;
operation(_) -> unsupported.
action(cancel) -> bulk_cancel;
action(retry) -> bulk_retry;
action(recover_build) -> recover_build.
item(cancel, Id, Workflow, Target, Command) ->
    Target#{schema_version => 1, command_id => item_id(Id, Workflow), reason => maps:get(reason, Command)};
item(retry, Id, Workflow, Target, _) ->
    Target#{schema_version => 1, command_id => item_id(Id, Workflow)};
item(recover_build, Id, Workflow, #{step_id := Step, rerun_steps := Also}, Command) ->
    {#{schema_version => 1, command_id => item_id(Id, Workflow), workflow_id => Workflow, step_id => Step,
        journal => maps:get(journal, Command, fresh)}, Also}.
dispatch(cancel, Instance, Context, Item) -> loom_control:cancel(Instance, Context, Item);
dispatch(retry, Instance, Context, Item) -> loom_control:retry(Instance, Context, Item);
dispatch(recover_build, Instance, Context, {Item, Also}) -> loom_control:rewind_with(Instance, Context, Item, Also).

actor(Context) -> maps:get(id, maps:get(actor, Context)).
key(Context, CommandId) -> hash({maps:get(scope, Context), CommandId}).
item_id(BatchId, WorkflowId) -> <<"bulk-", (hash({BatchId, WorkflowId}))/binary>>.
hash(Value) -> binary:encode_hex(crypto:hash(sha256, term_to_binary(Value, [deterministic])), lowercase).
