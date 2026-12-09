%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Optional host catalogs. These reports do not register workflows, place work,
%% probe Airlock, or claim that an external resource has been stopped.
-module(loom_resource_view).
-export([query/2]).
-callback snapshot(map(), map()) -> {ok, map()} | {error, term()}.

query(Instance, Context) ->
    Options = loom_instance:options(Instance),
    case allowed(Options, Context, observe_resources, #{}) of
        true ->
            Result = case maps:get(service_resources, Options, undefined) of
                undefined -> empty(not_configured);
                Config -> project(loom_executor_view:observe(Config, Context, fun validate/1),
                    Config, Instance, Options, Context)
            end,
            case allowed(Options, Context, observe_resources, #{}) of
                true -> {ok, Result};
                false -> loom_workflow:error_result(forbidden)
            end;
        false -> loom_workflow:error_result(forbidden)
    end.

allowed(Options, Context, Action, Resource) ->
    ok =:= loom_authorization:check(Options, Action, Context,
        Resource#{instance_id => maps:get(instance_id, Options), scope => maps:get(scope, Context)}).

empty(Status) -> #{schema_version => 1, status => Status, freshness => unknown,
    as_of_unix_ms => loom_clock:now_ms(), observed_at_unix_ms => null,
    stale_after_ms => null, services => [], workflows => [], sandboxes => []}.

project({error, Status}, _, _, _, _) -> empty(Status);
project({ok, Snapshot}, Config, Instance, Options, Context) ->
    Now = loom_clock:now_ms(), Age = maps:get(stale_after_ms, Config, 30000),
    At = maps:get(observed_at_unix_ms, Snapshot),
    Fresh = loom_executor_view:freshness(At, Now, Age), Scope = maps:get(scope, Context),
    Scoped = fun(Key) -> [R || R <- maps:get(Key, Snapshot), maps:get(scope, R) =:= Scope] end,
    Services = [maps:without([scope], R) || R <- Scoped(services), allowed(Options, Context, observe_service, #{})],
    Workflows = [W || R <- Scoped(workflows), W <- registry(R, Instance, Options, Context, Now, Age, Fresh)],
    Sandboxes = [S || R <- Scoped(sandboxes), S <- sandbox(R, Instance, Options, Context, Now, Age, Fresh)],
    #{schema_version => 1, status => available, freshness => Fresh, as_of_unix_ms => Now,
        observed_at_unix_ms => At, stale_after_ms => Age, services => Services,
        workflows => lists:sort(fun(A, B) -> {maps:get(name, A), maps:get(definition_version, A)} <
            {maps:get(name, B), maps:get(definition_version, B)} end, Workflows), sandboxes => Sandboxes}.

registry(R, Instance, Options, Context, Now, Age, Fresh) ->
    Identity = maps:with([registry_id, definition_version, definition_digest], R),
    case allowed(Options, Context, observe_workflow_definition, Identity) of
        false -> [];
        true ->
            %% A matching name/version alone is not enough. Only link a currently
            %% readable run with exactly the registered definition content digest.
            Runs = [maps:with([workflow_id, name, host_run_id, status, created_at_unix_ms], Run) || Id <- maps:get(run_ids, R),
                {ok, Run} <- [loom_query:get(Instance, Context, #{schema_version => 1, workflow_id => Id})],
                maps:get(definition_digest, Run) =:= maps:get(definition_digest, R)],
            case allowed(Options, Context, observe_workflow_definition, Identity) of
                true -> [(timed(maps:without([scope, run_ids], R), Now, Age, Fresh))#{runs => Runs}];
                false -> []
            end
    end.

sandbox(R, Instance, Options, Context, Now, Age, Fresh) ->
    Identity = maps:with([sandbox_id, provider, workflow_id, step_id, attempt_id], R),
    Query = (maps:with([workflow_id, step_id, attempt_id], R))#{schema_version => 1},
    case allowed(Options, Context, observe_sandbox, Identity) of
        false -> [];
        true -> case loom_query:attempt(Instance, Context, Query) of
            {ok, _} ->
                T = timed(maps:remove(scope, R), Now, Age, Fresh),
                Current = maps:get(freshness, T) =:= fresh,
                case allowed(Options, Context, observe_sandbox, Identity) of
                    true ->
                        Measurements = case Current of true -> T; false -> maps:without([cpu_millicores, memory_bytes], T) end,
                        [Measurements#{reported_state => maps:get(state, R), reported_cleanup => maps:get(cleanup, R),
                        state => case Current of true -> maps:get(state, R); false -> unknown end,
                        cleanup => case Current of true -> maps:get(cleanup, R); false -> unknown end}];
                    false -> []
                end;
            _ -> []
        end
    end.

timed(R, Now, Age, CollectionFresh) ->
    At = maps:get(observed_at_unix_ms, R, null),
    Fresh = case CollectionFresh of fresh -> loom_executor_view:freshness(At, Now, Age); _ -> CollectionFresh end,
    R#{freshness => Fresh, observed_at_unix_ms => At}.

validate({ok, S}) ->
    case loom_protocol:validate(resource_snapshot, S) of
        {ok, _} ->
            Services = maps:get(services, S), Workflows = maps:get(workflows, S), Sandboxes = maps:get(sandboxes, S),
            Unique = fun(Rows, Keys) -> Values = [maps:with(Keys, R) || R <- Rows],
                length(Values) =:= length(lists:usort(Values)) end,
            %% Bound expensive native link verification as well as report size.
            References = lists:sum([length(maps:get(run_ids, R)) || R <- Workflows]) + length(Sandboxes),
            Valid = References =< 32 andalso iolist_size(json:encode(S)) =< 65536
                andalso Unique(Services, [scope]) andalso Unique(Workflows, [scope, registry_id, definition_version])
                andalso Unique(Sandboxes, [scope, provider, sandbox_id])
                andalso lists:all(fun(R) -> Ids = maps:get(run_ids, R), length(Ids) =:= length(lists:usort(Ids)) end, Workflows),
            case Valid of true -> {ok, S}; false -> {error, invalid_response} end;
        _ -> {error, invalid_response}
    end;
validate({error, _}) -> {error, unavailable};
validate(_) -> {error, invalid_response}.
