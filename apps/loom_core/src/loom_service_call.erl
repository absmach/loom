%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Service calls: a step that runs a workflow another team exposes, in that
%% team's scope and under that team's authority (Temporal Nexus-style).
%%
%% The instance names the workflows it exposes:
%%
%%   services => #{<<"billing.charge">> => #{
%%       scope => #{application => <<"billing">>, resource => <<"payments">>, tenant => caller},
%%       actor => #{id => <<"svc-billing">>, authority_ref => <<"billing-runner">>},
%%       definition => ChargeDefinition}}
%%
%% `tenant => caller` runs the call in the caller's tenant; a binary fixes it. A
%% `service` step names one, with a static `input` and `input_from`, a map from
%% input field to a path into the caller's step input (`workflow`, `step`,
%% `dependencies`), so only the chosen values cross over. When the step is ready
%% the host is asked `call_service` for the caller; the call is then planned once
%% (its identity derives from the caller run and step) and submitted as the
%% service's actor, which needs `submit` like any submission. The callee has its
%% own deadline, limits and budget and records `called_by`. The caller learns
%% only the callee's workflow ID, status and final outputs; it cannot read the
%% callee run. A caller that stops cancels the call, as the service's actor.
-module(loom_service_call).
-include_lib("loom_store/include/loom_store.hrl").
-export([valid/1, check_definition/2, observe/3]).

-define(MAX_SERVICES, 64).
-define(MAX_OUTPUT, 16384).

%% Instance configuration.
valid(Services) when is_map(Services), map_size(Services) =< ?MAX_SERVICES ->
    lists:all(fun({Name, C}) -> id(Name) andalso service(C) end, maps:to_list(Services));
valid(_) -> false.

service(#{scope := #{application := A, resource := R} = Scope, actor := #{id := Id, authority_ref := Ref}, definition := D} = C) ->
    lists:all(fun(K) -> lists:member(K, [scope, actor, definition, description]) end, maps:keys(C))
        andalso lists:all(fun(K) -> lists:member(K, [application, resource, tenant]) end, maps:keys(Scope))
        andalso id(A) andalso id(R) andalso (maps:get(tenant, Scope, caller) =:= caller orelse id(maps:get(tenant, Scope)))
        andalso id(Id) andalso id(Ref)
        andalso element(1, loom_protocol:validate(definition, D)) =:= ok;
service(_) -> false.

services(Options) -> maps:get(services, Options, #{}).

%% Submission-time check: every service step names a configured service.
check_definition(Definition, Options) ->
    case problems(Definition, services(Options)) of
        [] -> ok;
        [{Path, Reason} | _] -> {error, #{schema_version => 1, code => invalid_input, path => Path, reason => Reason}}
    end.

problems(Definition, Services) ->
    Steps = maps:get(steps, Definition, []),
    [{[steps, Id, service], {unknown_service, Name}} || #{id := Id, kind := service, service := Name} <- Steps,
        not maps:is_key(Name, Services)]
        ++ lists:append(
            [problems(D, Services) || #{kind := Kind, definition := D} <- Steps, Kind =:= child orelse Kind =:= map] ++
            [problems(D, Services) || #{spawn := #{definitions := Defs}} <- Steps, #{definition := D} <- Defs] ++
            [problems(H, Services) || {ok, H} <- [maps:find(on_failure, Definition)]]).

%% Advance a waiting service step: wait, or {Status, Output} to settle it.
observe(P, T, O) ->
    W = loom_workflow:metadata(P),
    case maps:find(T#task.id, maps:get(service_calls, W, #{})) of
        error when P#project.status =/= active -> {cancelled, null};
        error -> plan(P, T, O);
        {ok, Call} -> follow(P, T, Call, O)
    end.

plan(P, T, O) ->
    W = loom_workflow:metadata(P), Caller = maps:get(context, W),
    Step = loom_workflow:step(P, T#task.id), Name = maps:get(service, Step),
    case maps:find(Name, services(O)) of
        error -> {failed, #{<<"reason">> => <<"service_not_configured">>}};
        {ok, Service} ->
            case loom_authorization:check(O, call_service, Caller,
                    #{workflow_id => P#project.id, step => Step, service => Name}) of
                ok ->
                    Context = callee_context(Service, Caller),
                    CommandId = <<"svc-", (binary:encode_hex(crypto:hash(sha256,
                        term_to_binary({P#project.id, T#task.id}, [deterministic])), lowercase))/binary>>,
                    Command = #{schema_version => 1, command_id => CommandId, host_run_id => CommandId,
                        definition => maps:get(definition, Service), input => input(P, Step, O)},
                    Call = #{service => Name, context => Context, command => Command,
                        workflow_id => loom_workflow:id(maps:get(instance_id, O), maps:get(scope, Context), CommandId)},
                    Store = loom_services:store(O),
                    Planned = loom_store:transaction(Store, fun() ->
                        {ok, Current} = loom_store:get(Store, projects, P#project.id),
                        CW = loom_workflow:metadata(Current), Calls = maps:get(service_calls, CW, #{}),
                        case {Current#project.status, maps:is_key(T#task.id, Calls)} of
                            {active, false} ->
                                Next = Current#project{planning_context = #{workflow => CW#{service_calls => Calls#{T#task.id => Call}}}},
                                _ = loom_workflow:save(Next, maps:get(statuses, CW), O, service_call_planned,
                                    #{<<"step_id">> => T#task.title, <<"service">> => Name,
                                      <<"service_workflow_id">> => maps:get(workflow_id, Call)}),
                                planned;
                            _ -> skip
                        end
                    end),
                    case Planned of planned -> submit(P, T, Call, O); skip -> wait end;
                _ -> {failed, #{<<"reason">> => <<"service_forbidden">>}}
            end
    end.

%% The callee runs in the service's scope (the caller's tenant unless fixed).
callee_context(#{scope := Scope, actor := Actor}, #{scope := CallerScope}) ->
    Tenant = case maps:get(tenant, Scope, caller) of caller -> maps:get(tenant, CallerScope); Fixed -> Fixed end,
    #{schema_version => 1, actor => Actor,
        scope => #{application => maps:get(application, Scope), tenant => Tenant, resource => maps:get(resource, Scope)}}.

%% Static input plus the chosen values of the caller's step input.
input(P, Step, O) ->
    W = loom_workflow:metadata(P), Ids = maps:get(task_ids, W), Store = loom_services:store(O),
    Source = #{<<"workflow">> => maps:get(input, maps:get(submission, W)), <<"step">> => maps:get(input, Step, #{}),
        <<"dependencies">> => maps:from_list([{D, loom_workflow:output(Dep)} || D <- maps:get(dependencies, Step),
            {ok, Dep} <- [loom_store:get(Store, tasks, maps:get(D, Ids))]])},
    maps:merge(maps:get(input, Step, #{}),
        maps:map(fun(_, Path) ->
            case loom_condition:lookup(Path, Source) of missing -> null; Value -> Value end
        end, maps:get(input_from, Step, #{}))).

submit(P, T, #{context := Context, command := Command, service := Name}, O) ->
    W = loom_workflow:metadata(P),
    {loom_service, Registry, _} = maps:get(job_sup, O),
    CalledBy = #{workflow_id => P#project.id, step_id => T#task.title, service => Name,
        scope => maps:get(scope, maps:get(context, W))},
    case loom_control:submit_scheduled(Registry, O#{called_by => CalledBy}, Context, Command) of
        {ok, _} -> wait;
        {error, #{code := unavailable}} -> wait;
        {error, #{code := Code}} -> {failed, #{<<"reason">> => atom_to_binary(Code), <<"service">> => Name}}
    end.

follow(P, T, #{workflow_id := Id, context := Context} = Call, O) ->
    Store = loom_services:store(O),
    case loom_store:get(Store, projects, Id) of
        {error, not_found} when P#project.status =/= active -> {cancelled, null};
        {error, not_found} -> submit(P, T, Call, O);
        {ok, Callee} ->
            case maps:get(workflow_id, maps:get(called_by, loom_workflow:metadata(Callee), #{}), none) =:= P#project.id of
                false -> {failed, #{<<"reason">> => <<"service_identity_conflict">>}};
                true -> settle(P, Callee, Context, O)
            end
    end.

settle(P, Callee, Context, O) ->
    Id = Callee#project.id,
    case Callee#project.status of
        completed -> output(Callee, O);
        Failed when Failed =:= failed; Failed =:= rejected ->
            {failed, #{<<"reason">> => <<"service_", (atom_to_binary(Failed))/binary>>, <<"service_workflow_id">> => Id}};
        cancelled -> {cancelled, #{<<"service_workflow_id">> => Id}};
        %% Suspended callee: the caller's step is uncertain, as for a child.
        suspended -> {uncertain, #{<<"service_workflow_id">> => Id}};
        _ when P#project.status =/= active -> cancel(Callee, Context, O), wait;
        _ -> wait
    end.

output(Callee, O) ->
    Store = loom_services:store(O),
    Tasks = loom_store:workflow_records(Store, tasks, Callee#project.id),
    Deps = lists:append([T#task.dependencies || T <- Tasks]),
    Output = #{<<"service_workflow_id">> => Callee#project.id,
        <<"output">> => maps:from_list([{T#task.title, loom_workflow:output(T)} || T <- Tasks, not lists:member(T#task.id, Deps)])},
    case iolist_size(json:encode(Output)) =< ?MAX_OUTPUT of
        true -> {completed, Output};
        false -> {failed, #{<<"reason">> => <<"service_output_too_large">>, <<"service_workflow_id">> => Callee#project.id}}
    end.

cancel(Callee, Context, O) ->
    {loom_service, Registry, _} = maps:get(job_sup, O),
    _ = loom_control:deliver(cancel, Registry, O, Context, #{schema_version => 1, workflow_id => Callee#project.id,
        command_id => <<"caller-cancel-", (integer_to_binary(maps:get(revision, loom_workflow:metadata(Callee))))/binary>>,
        reason => <<"caller_stopped">>}),
    ok.

id(B) -> is_binary(B) andalso byte_size(B) > 0 andalso byte_size(B) =< 256
    andalso unicode:characters_to_binary(B, utf8, utf8) =:= B.
