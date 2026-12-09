%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Host-owned instance supervisor. Native facades use its immutable configuration;
%% record-based project helpers remain internal lifecycle scaffolding.
-module(loom_instance).
-behaviour(supervisor).
-export([start_link/1, start_link/2, child_spec/1, dependencies/1, service/2, start_project/3, projects/1, options/1, valid_operation/1]).
-export([init/1]).

child_spec(Options) ->
    #{id => {?MODULE, maps:get(id, Options)}, start => {?MODULE, start_link, [Options]},
      type => supervisor, restart => restart(Options), shutdown => infinity}.

%% An ownership-loss shutdown requires deliberate host restart, not reacquisition
%% by a permanent child. Other backends retain their existing lifecycle.
restart(#{storage := {postgres, _}}) -> temporary;
restart(_) -> permanent.

start_link(Options) ->
    case validate(Options) of
        ok -> supervisor:start_link(?MODULE, Options);
        Error -> Error
    end.

%% An explicit OTP registration lets host supervision keep a stable reference.
%% The name is lifecycle configuration, never part of a serializable command.
start_link(Name, Options) ->
    case validate(Options) of
        ok -> supervisor:start_link(Name, ?MODULE, Options);
        Error -> Error
    end.

init(Options) ->
    Prepared = case maps:get(storage, Options, undefined) of
        {postgres, _} -> loom_pg_vocabulary:prepare();
        _ -> ok
    end,
    case Prepared of
        ok -> init_store(Options);
        {error, Reason} -> {stop, Reason}
    end.

init_store(Options) ->
    case loom_store:open(maps:get(id, Options), maps:get(storage, Options, undefined)) of
        {ok, Store} ->
            GuardOptions = loom_recovery:boot(Store, maps:get(recovery, Options, undefined)),
            Registry = ets:new(loom_instance_services, [protected, set, {read_concurrency, true}]),
            Deps = #{store => Store, job_sup => {loom_service, Registry, loom_job_sup},
                notification_server => {loom_service, Registry, loom_notification_service},
                capacity_manager => {loom_service, Registry, loom_capacity_manager}},
            Profile = maps:get(profile, Options, embedded),
            ProjectOptions = maps:merge(GuardOptions, maps:merge(maps:remove(continuation_command, maps:get(project_options, Options, #{})), Deps#{
                profile => Profile, instance_id => maps:get(id, Options),
                operations => maps:get(operations, Options, #{}),
                deployed_operations => loom_operations:new(),
                remote => maps:get(remote, Options, #{}),
                budget_microunits => maps:get(budget_microunits, Options, undefined),
                event_history_limit => maps:get(event_history_limit, Options, undefined),
                notification_types => maps:get(types, maps:get(notification, Options, #{}), []),
                operation_limit => maps:get(max_outstanding, maps:get(capacity, Options, #{}), infinity),
                when_full => maps:get(when_full, maps:get(capacity, Options, #{}), refuse),
                admission_queue => loom_admission_queue:new(Registry),
                activity => maps:get(activity, Options, undefined),
                executor_inventory => maps:get(executor_inventory, Options, undefined),
                service_resources => maps:get(service_resources, Options, undefined),
                telemetry => loom_telemetry:new(maps:get(telemetry, Options, false)),
                tracing => maps:get(tracing, Options, false),
                rate_limits => maps:get(rate_limits, Options, #{}),
                circuit_breakers => maps:get(circuit_breakers, Options, #{}),
                fault_injection => maps:get(fault_injection, Options, false),
                restart_recovery => maps:get(restart_recovery, Options, automatic),
                services => maps:get(services, Options, #{}),
                archive => maps:get(archive, Options, undefined),
                authorization => maps:get(authorization, Options, undefined)})),
            ok = loom_deployment:load(ProjectOptions),
            Children = [
                child(Registry, loom_worker_presence, [], worker),
                child(Registry, loom_notification_service, [unregistered,
                    (maps:get(notification, Options, #{}))#{store => Store, project_options => ProjectOptions}], worker),
                child(Registry, loom_capacity_manager, [unregistered,
                    (maps:get(capacity, Options, #{}))#{store => Store, instance_id => maps:get(id, Options),
                        budget_microunits => maps:get(budget_microunits, Options, undefined),
                        authorization => maps:get(authorization, Options, undefined)}], worker),
                child(Registry, loom_admission_queue, [ProjectOptions], worker),
                child(Registry, loom_project_sup_sup, [unregistered], supervisor),
                child(Registry, loom_job_sup, [unregistered], supervisor),
                child(Registry, loom_reconciler, [Registry, ProjectOptions], worker),
                child(Registry, loom_instance_recovery, [Registry, ProjectOptions], worker)
            ],
            %% Losing capabilities/capacity restarts every dependent workflow.
            %% Recovery preserves evidence and prevents blind operation replay.
            Flags = #{strategy => one_for_all, intensity => 5, period => 10},
            case Store of
                {loom_store_pg, _} ->
                    Guard = #{id => loom_instance_owner, start => {loom_instance_owner, start_link, [Store]},
                        type => worker, restart => transient, significant => true, shutdown => 5000},
                    {ok, {Flags#{auto_shutdown => any_significant}, [Guard | Children]}};
                _ -> {ok, {Flags, Children}}
            end;
        {error, Reason} -> {stop, Reason}
    end.

child(Registry, Module, Args, Type) ->
    #{id => Module, start => {loom_services, start_child, [Registry, Module, Module, Args]},
      type => Type, restart => permanent,
      shutdown => case Type of supervisor -> infinity; worker -> 5000 end}.

%% Read immutable child-spec configuration only at the external entry point.
%% Running services receive dependencies directly and never call their parent.
dependencies(Instance) ->
    {ok, #{start := {loom_services, start_child, [_, _, _, [unregistered, Deps]]}}} =
        supervisor:get_childspec(Instance, loom_notification_service),
    maps:with([store], Deps).

service(Instance, Name) ->
    {ok, #{start := {loom_services, start_child, [Registry, Name, _, _]}}} =
        supervisor:get_childspec(Instance, Name),
    loom_services:resolve({loom_service, Registry, Name}).

start_project(Instance, Project, Tasks) ->
    ok = gen_server:call(service(Instance, loom_instance_recovery), ready, 30000),
    {ok, #{start := {loom_services, start_child, [_, _, _, [_, Options]]}}} =
        supervisor:get_childspec(Instance, loom_instance_recovery),
    loom_project_sup_sup:start_project(service(Instance, loom_project_sup_sup), Project, Tasks, Options).
projects(Instance) -> loom_project_sup_sup:projects(service(Instance, loom_project_sup_sup)).

options(Instance) ->
    {ok, #{start := {loom_services, start_child, [_, _, _, [_, Options]]}}} =
        supervisor:get_childspec(Instance, loom_instance_recovery),
    Options.

validate(Options) when is_map(Options) ->
    Allowed = [archive, recovery, tracing, remote, id, storage, capacity, notification, project_options, profile, operations, authorization, activity, executor_inventory, service_resources, telemetry, budget_microunits, event_history_limit, rate_limits, services, circuit_breakers, fault_injection, restart_recovery],
    Id = maps:get(id, Options, undefined),
    ValidId = is_binary(Id) andalso byte_size(Id) > 0 andalso byte_size(Id) =< 256
        andalso unicode:characters_to_binary(Id, utf8, utf8) =:= Id,
    Capacity = maps:get(capacity, Options, #{}),
    Notification = maps:get(notification, Options, #{}),
    Valid = ValidId andalso lists:all(fun(K) -> lists:member(K, Allowed) end, maps:keys(Options))
        andalso valid_storage(maps:get(storage, Options, undefined))
        andalso (not maps:is_key(budget_microunits, Options) orelse valid_units(maps:get(budget_microunits, Options)))
        andalso (not maps:is_key(event_history_limit, Options) orelse valid_history_limit(maps:get(event_history_limit, Options)))
        andalso is_boolean(maps:get(telemetry, Options, false))
        andalso is_boolean(maps:get(tracing, Options, false))
        andalso is_boolean(maps:get(fault_injection, Options, false))
        andalso lists:member(maps:get(restart_recovery, Options, automatic), [automatic, explicit])
        andalso loom_rate_limit:valid(maps:get(rate_limits, Options, #{}))
        andalso loom_circuit_breaker:valid(maps:get(circuit_breakers, Options, #{}))
        andalso loom_service_call:valid(maps:get(services, Options, #{}))
        andalso valid_authorization(maps:get(archive, Options, undefined))
        andalso valid_authorization(maps:get(recovery, Options, undefined))
        andalso (not maps:is_key(recovery, Options) orelse is_tuple(maps:get(storage,Options)))
        andalso valid_remote(maps:get(remote, Options, #{}))
        andalso valid_capacity(Capacity) andalso valid_notification(Notification)
        andalso is_map(maps:get(project_options, Options, #{}))
        andalso lists:member(maps:get(profile, Options, embedded), [embedded])
        andalso valid_operations(maps:get(operations, Options, #{}))
        andalso valid_authorization(maps:get(activity, Options, undefined))
        andalso valid_inventory(maps:get(executor_inventory, Options, undefined))
        andalso valid_inventory(maps:get(service_resources, Options, undefined))
        andalso valid_authorization(maps:get(authorization, Options, undefined)),
    case Valid of true -> ok; false -> {error, invalid_instance_options} end;
validate(_) -> {error, invalid_instance_options}.

valid_storage({postgres, #{name := Name, config := Config} = Pool}) ->
    is_atom(Name) andalso map_size(Pool) =:= 2 andalso
        case loom_pg_config:validate(Config) of {ok, _} -> true; _ -> false end;
valid_storage(Storage) -> Storage =:= ets.

valid_capacity(C) when is_map(C) ->
    Max = maps:get(max_workers, C, 4), Budgets = maps:get(project_budgets, C, #{}),
    lists:all(fun(K) -> lists:member(K, [max_workers, max_outstanding, when_full, global_budget, project_budgets]) end, maps:keys(C))
        andalso is_integer(Max) andalso Max > 0 andalso Max =< 1024
        andalso valid_outstanding(maps:get(max_outstanding, C, infinity))
        andalso lists:member(maps:get(when_full, C, refuse), [wait, refuse])
        andalso valid_budget(maps:get(global_budget, C, infinity))
        andalso is_map(Budgets) andalso lists:all(fun valid_budget/1, maps:values(Budgets));
valid_capacity(_) -> false.
valid_outstanding(infinity) -> true;
valid_outstanding(N) -> is_integer(N) andalso N >= 0 andalso N =< 1000000.
valid_budget(infinity) -> true;
valid_budget(B) -> is_number(B) andalso B >= 0.
valid_notification(N) when is_map(N) ->
    lists:all(fun(K) -> lists:member(K, [adapter, adapter_options, types, max_attempts,
            retry_delay_ms, timeout_ms, poll_ms, stalled]) end, maps:keys(N))
        andalso (not maps:is_key(stalled, N) orelse loom_stall:valid(maps:get(stalled, N)))
        andalso is_atom(maps:get(adapter, N, loom_notification_adapter_log))
        andalso is_map(maps:get(adapter_options, N, #{}))
        andalso is_list(maps:get(types, N, [])) andalso length(maps:get(types, N, [])) =< 16
        andalso lists:all(fun(T) -> lists:member(T, loom_notify:types()) end, maps:get(types, N, []))
        andalso bounded(maps:get(max_attempts, N, 8), 1, 32)
        andalso bounded(maps:get(retry_delay_ms, N, 1000), 0, 60000)
        andalso bounded(maps:get(timeout_ms, N, 5000), 1, 30000)
        andalso bounded(maps:get(poll_ms, N, 1000), 10, 60000);
valid_notification(_) -> false.
bounded(V, Min, Max) -> is_integer(V) andalso V >= Min andalso V =< Max.

valid_operations(Registry) when is_map(Registry), map_size(Registry) =< 256 ->
    lists:all(fun valid_operation/1, maps:to_list(Registry));
valid_operations(_) -> false.
valid_operation({{Name, Version}, #{module := Module, options := Options, effect := Effect} = Entry}) ->
            is_binary(Name) andalso byte_size(Name) > 0 andalso byte_size(Name) =< 256 andalso
            is_binary(Version) andalso byte_size(Version) > 0 andalso byte_size(Version) =< 256 andalso
            unicode:characters_to_binary(Name, utf8, utf8) =:= Name andalso
            unicode:characters_to_binary(Version, utf8, utf8) =:= Version andalso
            is_atom(Module) andalso is_map(Options) andalso
            (not maps:is_key(pool,Entry) orelse (maps:get(dispatch,Entry,execute)=:=remote andalso is_binary(maps:get(pool,Entry)) andalso byte_size(maps:get(pool,Entry))>0 andalso byte_size(maps:get(pool,Entry))=<256 andalso unicode:characters_to_binary(maps:get(pool,Entry))=:=maps:get(pool,Entry))) andalso
            (not maps:is_key(reserve_microunits, Entry) orelse valid_units(maps:get(reserve_microunits, Entry))) andalso
            %% Host consent to retry definite billable failures; meaningless (and
            %% rejected) for an uncertain mutation.
            lists:member(maps:get(automatic_retry, Entry, false), [true, false]) andalso
            not (maps:get(automatic_retry, Entry, false) =:= true andalso Effect =:= uncertain_mutation) andalso
            lists:member(maps:get(journaled, Entry, false), [true, false]) andalso
            %% How a journaled step recovers from a lost worker (autonomous recovery).
            (not maps:is_key(recovery, Entry) orelse
                (maps:get(journaled, Entry, false) =:= true andalso valid_recovery(maps:get(recovery, Entry)))) andalso
            %% A remote operation's own lease (loom_remote:lease_ms/2).
            (not maps:is_key(lease_ms, Entry) orelse
                (maps:get(dispatch, Entry, execute) =:= remote andalso valid_lease(maps:get(lease_ms, Entry)))) andalso
            lists:all(fun(K) -> lists:member(K, [module, options, effect, dispatch, reserve_microunits, pool, automatic_retry, journaled, recovery, lease_ms, contract]) end, maps:keys(Entry)) andalso
            valid_contract(maps:get(contract, Entry, #{})) andalso
            lists:member(maps:get(dispatch, Entry, execute), [execute, submit, remote]) andalso
            lists:member(Effect, [read_only, billable, idempotent_mutation, uncertain_mutation]);
valid_operation(_) -> false.
%% What an operation does, takes and returns, for whoever writes workflows. It is
%% shown and checked while authoring (Loom.Authoring.Schema); no run depends on it.
valid_contract(C) when is_map(C) ->
    maps:keys(maps:without([<<"description">>, <<"input_schema">>, <<"output_schema">>], C)) =:= [] andalso
        (case C of #{<<"description">> := D} -> is_binary(D) andalso byte_size(D) =< 512; _ -> true end) andalso
        lists:all(fun(K) -> is_map(maps:get(K, C, #{})) end, [<<"input_schema">>, <<"output_schema">>]) andalso
        erlang:external_size(C) =< 16384;
valid_contract(_) -> false.
valid_recovery(R) when is_map(R) ->
    lists:all(fun({billable, V}) -> lists:member(V, [retry, suspend]);
                 ({uncertain, V}) -> lists:member(V, [suspend, reconcile]);
                 ({on_unresolved, V}) -> lists:member(V, [suspend, fail, surface]);
                 (_) -> false end, maps:to_list(R));
valid_recovery(_) -> false.
valid_authorization(undefined) -> true;
valid_authorization(#{module := Module, options := Options} = Policy) ->
    is_atom(Module) andalso is_map(Options) andalso map_size(Policy) =:= 2;
valid_authorization(_) -> false.

valid_units(N) -> is_integer(N) andalso N >= 0 andalso N =< 9007199254740991.
valid_history_limit(N) -> is_integer(N) andalso N >= 1 andalso N =< 10000.

valid_inventory(undefined) -> true;
valid_inventory(#{module := Module, options := Options} = C) ->
    Age = maps:get(stale_after_ms, C, 30000),
    is_atom(Module) andalso is_map(Options) andalso is_integer(Age) andalso Age >= 100 andalso Age =< 300000
        andalso lists:all(fun(K) -> lists:member(K, [module, options, stale_after_ms]) end, maps:keys(C));
valid_inventory(_) -> false.

%% Leases of 3 s to 10 min: short enough to notice a lost worker in seconds,
%% long enough for a renewal round trip at a third of it.
valid_lease(L) -> is_integer(L) andalso L >= 3000 andalso L =< 600000.
valid_remote(R) when is_map(R) ->
    Max=maps:get(max_outstanding,R,64), Grace=maps:get(cancel_grace_ms,R,0),
    lists:all(fun(K)->lists:member(K,[max_outstanding,recovery,cancel_grace_ms,lease_ms]) end,maps:keys(R)) andalso
    valid_lease(maps:get(lease_ms,R,30000)) andalso
    is_integer(Max) andalso Max>=1 andalso Max=<1024 andalso
    is_integer(Grace) andalso Grace>=0 andalso Grace=<30000 andalso
    lists:member(maps:get(recovery,R,explicit),[explicit,reattach]);
valid_remote(_) -> false.
