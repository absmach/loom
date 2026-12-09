%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Host-reported inventory. No scheduling, probing, durable health or inference
%% from attempts. The host owns observation collection and executor identity.
-module(loom_executor_view).
-export([query/2, observe/3, freshness/3]).
-callback snapshot(map(), map()) -> {ok, map()} | {error, term()}.

query(Options, Context) ->
    Resource = #{instance_id => maps:get(instance_id, Options)},
    case loom_authorization:check(Options, observe_executors, Context, Resource) of
        ok ->
            Result = case maps:get(executor_inventory, Options, undefined) of
                undefined -> empty(not_configured);
                Config -> project(observe(Config, Context, fun validate/1), Config, Options, Context)
            end,
            %% Recheck collection authority after a potentially slow host callback.
            case loom_authorization:check(Options, observe_executors, Context, Resource) of
                ok -> {ok, Result};
                Error -> Error
            end;
        Error -> Error
    end.

empty(Status) -> #{schema_version => 1, status => Status, freshness => unknown,
    as_of_unix_ms => loom_clock:now_ms(), observed_at_unix_ms => null,
    stale_after_ms => null, executors => []}.

project({error, Status}, _, _, _) -> empty(Status);
project({ok, Snapshot}, Config, Options, Context) ->
    Now = loom_clock:now_ms(), Age = maps:get(stale_after_ms, Config, 30000),
    At = maps:get(observed_at_unix_ms, Snapshot), Fresh = freshness(At, Now, Age),
    Scope = maps:get(scope, Context),
    Rows = [row(E, Now, Age, Fresh) || E <- maps:get(executors, Snapshot), maps:get(scope, E) =:= Scope,
        ok =:= loom_authorization:check(Options, observe_executor, Context,
            #{instance_id => maps:get(instance_id, Options), executor_id => maps:get(executor_id, E), scope => Scope})],
    #{schema_version => 1, status => available, as_of_unix_ms => Now,
        observed_at_unix_ms => At, stale_after_ms => Age, freshness => Fresh,
        executors => lists:sort(fun(A, B) -> maps:get(executor_id, A) < maps:get(executor_id, B) end, Rows)}.

row(E, Now, Age, CollectionFresh) ->
    At = maps:get(observed_at_unix_ms, E, null),
    Fresh = case CollectionFresh of fresh -> freshness(At, Now, Age); _ -> CollectionFresh end,
    Current = Fresh =:= fresh, Reported = maps:get(health, E),
    #{executor_id => maps:get(executor_id, E), name => maps:get(name, E),
        reported_health => Reported, health => case Current of true -> Reported; false -> unknown end,
        freshness => Fresh, observed_at_unix_ms => At,
        active => case Current of true -> maps:get(active, E, null); false -> null end,
        connectivity => case Current of true -> maps:get(connectivity, E, unknown); false -> unknown end,
        eligible_operations => case Current of true -> maps:get(eligible_operations, E, null); false -> null end,
        capabilities => case Current of true -> maps:get(capabilities, E, null); false -> null end,
        max_concurrency => case Current of true -> maps:get(max_concurrency, E, null); false -> null end}.

freshness(null, _, _) -> unknown;
freshness(At, Now, _) when At > Now -> clock_skew;
freshness(At, Now, Age) when Now - At >= Age -> stale;
freshness(_, _, _) -> fresh.

%% Each read has one short-lived guardian and one callback worker. The guardian
%% bounds callback lifetime even if the querying process exits. Aliases discard
%% late replies; callback failures never restart an instance or its workflows.
observe(#{module := Module, options := ProviderOptions}, Context, Validate) ->
    Caller = self(), Alias = alias(),
    {Guardian, Monitor} = spawn_monitor(fun() ->
        process_flag(trap_exit, true), Owner = monitor(process, Caller), Me = self(),
        Worker = spawn_opt(fun() ->
            Reply = try Validate(Module:snapshot(Context, ProviderOptions)) catch _:_ -> {error, unavailable} end,
            Me ! {observation, self(), Reply}
        end, [link, {max_heap_size, #{size => 1048576, kill => true, error_logger => false}}]),
        Reply = receive
            {observation, Worker, Value} -> Value;
            {'EXIT', Worker, _} -> {error, unavailable};
            {'DOWN', Owner, process, Caller, _} -> {error, unavailable}
        after 250 -> {error, unavailable} end,
        unlink(Worker), exit(Worker, kill), demonitor(Owner, [flush]),
        Alias ! {Alias, Reply}
    end),
    try receive
        {Alias, Reply} -> Reply;
        {'DOWN', Monitor, process, Guardian, _} -> {error, unavailable}
    after 350 -> exit(Guardian, kill), {error, unavailable} end
    after unalias(Alias), demonitor(Monitor, [flush]),
        receive {Alias, _} -> ok after 0 -> ok end
    end.

validate({ok, Snapshot}) ->
    case loom_protocol:validate(executor_snapshot, Snapshot) of
        {ok, _} ->
            Rows = maps:get(executors, Snapshot),
            Keys = [{maps:get(scope, E), maps:get(executor_id, E)} || E <- Rows],
            case length(Keys) =:= length(lists:usort(Keys)) andalso iolist_size(json:encode(Snapshot)) =< 65536 of
                true -> {ok, Snapshot};
                false -> {error, invalid_response}
            end;
        _ -> {error, invalid_response}
    end;
validate({error, _}) -> {error, unavailable};
validate(_) -> {error, invalid_response}.
