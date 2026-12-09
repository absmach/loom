%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Durable workflow notifications. A notification is recorded in the same commit
%% as the workflow transition that causes it, so a crash cannot lose or invent
%% one. Delivery is separate and at least once (loom_notification_service);
%% receivers deduplicate on the stable notification id.
%%
%% Packages carry identity, status and step ids only: never inputs, outputs,
%% receipts or credentials. Only host-configured types are recorded.
-module(loom_notify).
-include_lib("loom_store/include/loom_store.hrl").
-export([types/0, derive/6, nudge/2, package/1, record/5]).

types() -> [run_failed, run_suspended, run_completed, run_cancelled, run_rejected,
    approval_needed, budget_blocked, run_stalled, circuit_opened, build_rolled_back].

%% Prior is the stored project before this save (or `none` on submission);
%% Updated is the project being committed with its new statuses.
%% A failed run whose definition declares `on_failure` records an internal
%% `run_failure_handler` (whatever the host's types): its delivery starts the
%% handler run and never reaches the host adapter.
derive(Prior, Updated, Statuses, Type, Revision, Options) ->
    Handler = case {Prior, Updated} of
        {#project{status = failed}, _} -> [];
        {_, #project{status = failed}} ->
            case maps:is_key(on_failure, maps:get(definition, loom_workflow:metadata(Updated))) of
                true -> [record(Updated, run_failure_handler, undefined, Revision, Options)];
                false -> []
            end;
        _ -> []
    end,
    Handler ++ children(Prior, Updated, Revision, Options)
        ++ host(Prior, Updated, Statuses, Type, Revision, Options).

%% A run that ends without completing stops the runs it started (loom_children).
children(Prior, Updated, Revision, Options) ->
    Ended = fun(#project{status = S}) -> lists:member(S, [failed, cancelled, rejected]); (_) -> false end,
    case Ended(Updated) andalso not Ended(Prior)
            andalso loom_children:left(loom_services:store(Options), Updated) =/= [] of
        true -> [record(Updated, run_children_stop, undefined, Revision, Options)];
        false -> []
    end.

host(_, _, _, _, _, #{notification_types := []}) -> [];
host(Prior, Updated, Statuses, Type, Revision, #{notification_types := Wanted} = Options) ->
    PriorStatus = case Prior of #project{status = S} -> S; _ -> none end,
    PriorStatuses = case Prior of
        #project{} -> maps:get(statuses, loom_workflow:metadata(Prior), #{});
        _ -> #{}
    end,
    %% A failed or suspended run names the step that failed or is uncertain.
    Stuck = fun(Wanted0) ->
        case [Task || {Task, S} <- lists:sort(maps:to_list(Statuses)), lists:member(S, Wanted0)] of
            [First | _] -> First;
            [] -> undefined
        end
    end,
    Run = case {PriorStatus, Updated#project.status} of
        {Same, Same} -> [];
        {_, failed} -> [{run_failed, Stuck([failed, uncertain])}];
        {_, suspended} -> [{run_suspended, Stuck([uncertain, failed])}];
        {_, completed} -> [{run_completed, undefined}];
        {_, cancelled} -> [{run_cancelled, undefined}];
        {_, rejected} -> [{run_rejected, undefined}];
        _ -> []
    end,
    Gates = [{approval_needed, Task} || {Task, waiting_gate} <- lists:sort(maps:to_list(Statuses)),
        maps:get(Task, PriorStatuses, undefined) =/= waiting_gate],
    Budget = case Type of operation_budget_denied -> [{budget_blocked, undefined}]; _ -> [] end,
    [record(Updated, Kind, Task, Revision, Options)
        || {Kind, Task} <- Run ++ Gates ++ Budget, lists:member(Kind, Wanted)];
host(_, _, _, _, _, _) -> [].

record(P, Kind, Task, Revision, Options) ->
    W = loom_workflow:metadata(P),
    Id = <<"ntf-", (binary:encode_hex(crypto:hash(sha256, term_to_binary(
        {maps:get(instance_id, Options), P#project.id, Revision, Kind, Task}, [deterministic])), lowercase))/binary>>,
    Now = loom_clock:now_ms(),
    Step = case Task of
        undefined -> null;
        _ -> hd([maps:get(id, S) || S <- maps:get(steps, maps:get(definition, W)),
            maps:get(maps:get(id, S), maps:get(task_ids, W)) =:= Task])
    end,
    Definition = maps:get(definition, W),
    Content = #{schema_version => 1, notification_id => Id, type => Kind,
        instance_id => maps:get(instance_id, W), scope => maps:get(scope, maps:get(context, W)),
        workflow_id => P#project.id, host_run_id => maps:get(host_run_id, maps:get(submission, W)),
        name => maps:get(name, Definition), definition_version => maps:get(definition_version, Definition),
        workflow_status => P#project.status, workflow_revision => Revision, step_id => Step,
        tags => maps:get(tags, maps:get(submission, W), []),
        actor_id => P#project.requested_by, at_unix_ms => Now},
    #notification{id = Id, project_id = P#project.id, task_id = Task, type = Kind,
        recipient = P#project.requested_by, status = pending, content = Content,
        delivery = #{attempts => 0, next_attempt_unix_ms => 0}, at = Now}.

%% Wake the delivery owner after a commit. A missed nudge only delays delivery
%% until its next poll; it never loses a recorded notification.
nudge(_, []) -> ok;
nudge(Options, _) ->
    case maps:find(notification_server, Options) of
        {ok, Server} -> try gen_server:cast(loom_services:resolve(Server), nudge) catch _:_ -> ok end;
        error -> ok
    end,
    ok.

package(#notification{content = Content, delivery = Delivery}) ->
    Content#{attempt => maps:get(attempts, Delivery, 0) + 1}.
