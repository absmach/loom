%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Native child orchestration. Intent is committed before child submission;
%% deterministic command identity resolves lost replies without duplicate children.
-module(loom_children).
-include_lib("loom_store/include/loom_store.hrl").
-export([tick/2, authority/2, open_ancestor/1, operations/1, size/1, check_submission/2,
    submit_runtime/5, cancel_runtime/2, left/2, stop_left/2, waiting_runtime/2, any_child_waiting/2]).

%% A descendant may act while every ancestor is running or suspended for the host's inspection. A
%% suspended child suspends its parent's join, so recovering that child (inspect, then retry or
%% resume) must not wait for the parent, which resumes and joins only after it. A cancelling, failed
%% or completed ancestor stops all descendant work. Used for execution authority and budget admission.
open_ancestor(A) -> lists:member(A#project.status, [active, suspended]).

check_submission(P, Store) ->
    W = loom_workflow:metadata(P),
    case maps:find(orchestrated_parent, W) of
        error -> ok;
        %% A runtime child must match the parent's spawning journal entry.
        {ok, ParentId} when is_map_key(orchestrated_entry, W) ->
            {ok, Parent} = loom_store:get(Store, projects, ParentId),
            PW = loom_workflow:metadata(Parent),
            Task = maps:get(maps:get(orchestrated_step, W), maps:get(task_ids, PW)),
            {ok, #journal_entry{data = #{kind := spawn, status := spawning, child_workflow_id := ChildId,
                command_id := CommandId}}} =
                loom_store:get(Store, journal_entries, {ParentId, Task, maps:get(orchestrated_entry, W)}),
            true = ChildId =:= P#project.id andalso CommandId =:= maps:get(command_id, maps:get(submission, W)),
            true = maps:get(scope, maps:get(context, PW)) =:= maps:get(scope, maps:get(context, W)),
            true = Parent#project.status =:= active andalso loom_clock:now_ms() < maps:get(deadline, PW),
            ok;
        {ok, ParentId} ->
            {ok, Parent} = loom_store:get(Store, projects, ParentId),
            PW = loom_workflow:metadata(Parent),
            Step = maps:get(orchestrated_step, W), Task = maps:get(Step, maps:get(task_ids, PW)),
            #{workflow_id := ChildId, command := Command} =
                planned(maps:get(Task, maps:get(children, PW)), maps:get(orchestrated_item, W, none)),
            true = ChildId =:= P#project.id andalso Command =:= maps:get(submission, W),
            true = maps:get(scope, maps:get(context, PW)) =:= maps:get(scope, maps:get(context, W)),
            true = Parent#project.status =:= active andalso
                maps:get(Task, maps:get(statuses, PW)) =:= waiting_child andalso
                loom_clock:now_ms() < maps:get(deadline, PW),
            ok
    end.

operations(Definition) ->
    {#{steps := Steps}, _} = loom_loop:expand(Definition),
    lists:append([case S of
        #{kind := operation, operation := N, operation_version := V, spawn := #{definitions := Defs}} ->
            [{maps:get(id, S), {N, V}} | lists:append([operations(D) || #{definition := D} <- Defs])];
        #{kind := operation, operation := N, operation_version := V} -> [{maps:get(id, S), {N, V}}];
        #{kind := Kind, definition := Child} when Kind =:= child; Kind =:= map -> operations(Child);
        _ -> []
    end || S <- Steps]).
size(Definition) -> size(Definition, 0).
%% A map step counts as `max_items` children of its definition.
size(Definition, Depth) ->
    {#{steps := Steps}, _} = loom_loop:expand(Definition),
    Children = [{1, size(D, Depth + 1)} || #{kind := child, definition := D} <- Steps]
        ++ [{N, size(D, Depth + 1)} || #{kind := map, definition := D, max_items := N} <- Steps],
    {length(Steps) + lists:sum([K * N || {K, {N, _, _}} <- Children]),
        lists:sum([K * (1 + N) || {K, {_, N, _}} <- Children]),
        lists:max([Depth | [N || {_, {_, _, N}} <- Children]])}.

authority(P, O) ->
    Ancestors = tl(loom_call_usage:ancestors(loom_services:store(O), P)),
    case lists:all(fun(A) -> open_ancestor(A) andalso
        loom_clock:now_ms() < maps:get(deadline, loom_workflow:metadata(A)) end, Ancestors) of
        true -> ok;
        false -> loom_workflow:error_result(parent_not_active)
    end.

%% A declared child step's planned child, or one item of a map step's.
planned(I, none) -> I;
planned(#{items := Items}, N) -> lists:nth(N + 1, Items).

tick(P, O) ->
    Store = loom_services:store(O),
    Tasks = [T || T = #task{worker_type = Kind, status = waiting_child} <-
        loom_store:workflow_records(Store, tasks, P#project.id), lists:member(Kind, [child, map, service])],
    lists:filtermap(fun(T) ->
        Observed = case T#task.worker_type of
            service -> {ok, Current} = loom_store:get(Store, projects, P#project.id),
                loom_service_call:observe(Current, T, O);
            _ -> child(T, O)
        end,
        case Observed of wait -> false; Action -> {true, {T#task.id, Action}} end
    end, Tasks).

child(T, O) ->
    Store = loom_services:store(O),
    {ok, P} = loom_store:get(Store, projects, T#task.project_id),
    W = loom_workflow:metadata(P),
    case maps:find(T#task.id, maps:get(children, W, #{})) of
        error when P#project.status =/= active -> {cancelled, null};
        error ->
            case intent(P, T, O) of
                {ok, _} -> wait;
                {done, Action} -> Action;
                {error, #{code := forbidden}} -> {failed, #{<<"reason">> => <<"child_forbidden">>}};
                _ -> wait
            end;
        {ok, #{items := Items}} -> observe_map(P, T, Items, O);
        {ok, I} -> act(P, T, I, none, state(P, T, I, O), P#project.status =/= active, O)
    end.

%% Child commands are planned once, before any child is submitted. Their command
%% IDs are derived from the parent, step and item, so a lost reply never starts a
%% second child.
intent(P, T, O) ->
    Store = loom_services:store(O), C = maps:get(context, loom_workflow:metadata(P)),
    Step = loom_workflow:step(P, T#task.id),
    case commands(P, T, Step, O) of
        {error, Reason} -> {done, {failed, #{<<"reason">> => Reason}}};
        {ok, Commands} ->
            loom_store:authorized_transaction(Store,
                fun() -> loom_store:get(Store, projects, P#project.id) end,
                fun({ok, Current}) -> loom_authorization:check(O, child_start, C,
                    #{workflow_id => Current#project.id, step => Step}) end,
                fun({ok, Current}) ->
                    W = loom_workflow:metadata(Current), Children = maps:get(children, W, #{}),
                    case {Current#project.status, maps:find(T#task.id, Children)} of
                        {active, error} ->
                            Planned = [#{workflow_id => loom_workflow:id(maps:get(instance_id, O), maps:get(scope, C),
                                maps:get(command_id, Cmd)), command => Cmd} || Cmd <- Commands],
                            {Entry, Event} = case maps:get(kind, Step) of
                                child -> [I] = Planned, {I, #{<<"child_workflow_id">> => maps:get(workflow_id, I)}};
                                map -> {#{items => Planned},
                                    #{<<"child_workflow_ids">> => [maps:get(workflow_id, I) || I <- Planned]}}
                            end,
                            Next = Current#project{planning_context = #{workflow => W#{children => Children#{T#task.id => Entry}}}},
                            Saved = loom_workflow:save(Next, maps:get(statuses, W), O, child_planned,
                                Event#{<<"step_id">> => T#task.title}),
                            {ok, Saved};
                        _ -> {ok, Current}
                    end
                end)
    end.

commands(P, T, Step = #{kind := child}, _) ->
    CommandId = command_id({P#project.id, T#task.id}),
    {ok, [#{schema_version => 1, command_id => CommandId, host_run_id => CommandId,
        definition => maps:get(definition, Step), input => maps:get(input, Step)}]};
commands(P, T, Step = #{kind := map, over := #{step := From, path := Path}}, O) ->
    W = loom_workflow:metadata(P),
    Output = case loom_store:get(loom_services:store(O), tasks, maps:get(From, maps:get(task_ids, W))) of
        {ok, Source = #task{status = completed}} -> loom_workflow:output(Source);
        _ -> missing
    end,
    case loom_condition:lookup(Path, Output) of
        Items when is_list(Items), length(Items) =< map_get(max_items, Step) ->
            Shared = maps:get(input, Step, #{}),
            Commands = [begin
                CommandId = command_id({P#project.id, T#task.id, N}),
                #{schema_version => 1, command_id => CommandId, host_run_id => CommandId,
                    definition => maps:get(definition, Step),
                    input => Shared#{<<"item">> => Item, <<"index">> => N}}
            end || {N, Item} <- lists:zip(lists:seq(0, length(Items) - 1), Items)],
            case lists:all(fun(Cmd) -> element(1, loom_protocol:validate(submission, Cmd)) =:= ok end, Commands) of
                true -> {ok, Commands};
                false -> {error, <<"map_item_invalid">>}
            end;
        Items when is_list(Items) -> {error, <<"map_too_many_items">>};
        _ -> {error, <<"map_over_not_list">>}
    end.

command_id(Seed) ->
    <<"child-", (binary:encode_hex(crypto:hash(sha256, term_to_binary(Seed)), lowercase))/binary>>.

%% Join a map step's children in item order. A suspended child suspends the step
%% at once, as for a declared child. Under on_item_failure `fail` (the default),
%% the first failed or cancelled child stops the step: unstarted items are never
%% submitted and running ones are cancelled, and the step fails once all have
%% stopped. Under `continue` every child runs to the end and the output reports
%% each one's status.
observe_map(P, T, Items, O) ->
    Step = loom_workflow:step(P, T#task.id),
    Mode = maps:get(on_item_failure, Step, fail),
    Indexed = lists:zip(lists:seq(0, length(Items) - 1), Items),
    States = [{N, I, state(P, T, I, O)} || {N, I} <- Indexed],
    Broken = [N || {N, _, {done, {Status, _}}} <- States, Status =:= failed orelse Status =:= cancelled],
    Stop = P#project.status =/= active orelse (Mode =:= fail andalso Broken =/= []),
    Actions = [{N, I, act(P, T, I, N, S, Stop, O)} || {N, I, S} <- States],
    case {[A || {_, _, A = {uncertain, _}} <- Actions], lists:member(wait, [A || {_, _, A} <- Actions])} of
        {[Uncertain | _], _} -> Uncertain;
        {[], true} -> wait;
        {[], false} when P#project.status =/= active -> {cancelled, null};
        {[], false} -> joined(P, Mode, Actions)
    end.

joined(P, fail, Actions) ->
    Failed = [{N, I, A} || {N, I, A = {failed, _}} <- Actions],
    case Failed ++ [{N, I, A} || {N, I, A = {cancelled, _}} <- Actions] of
        [{N, #{workflow_id := Id}, {Status, _}} | _] ->
            {failed, #{<<"reason">> => <<"map_item_", (atom_to_binary(Status))/binary>>,
                <<"index">> => N, <<"child_workflow_id">> => Id}};
        [] -> items(P, Actions)
    end;
joined(P, continue, Actions) -> items(P, Actions).

items(P, Actions) ->
    Output = #{<<"items">> => [#{<<"status">> => atom_to_binary(Status), <<"workflow_id">> => Id,
        <<"output">> => case Status of completed -> Out; _ -> null end}
        || {_, #{workflow_id := Id}, {Status, Out}} <- Actions]},
    Limit = maps:get(max_output_bytes, maps:get(limits, maps:get(definition, loom_workflow:metadata(P)))),
    case iolist_size(json:encode(Output)) =< Limit of
        true -> {completed, Output};
        false -> {failed, #{<<"reason">> => <<"output_limit_exceeded">>}}
    end.

%% A planned child's current state, read without side effects.
state(P, T, #{workflow_id := Id}, O) ->
    Store = loom_services:store(O),
    case loom_store:get(Store, projects, Id) of
        {error, not_found} -> missing;
        {ok, Child} ->
            CW = loom_workflow:metadata(Child),
            case maps:get(orchestrated_parent, CW, none) =:= P#project.id andalso
                    maps:get(orchestrated_step, CW, none) =:= T#task.title of
                false -> {done, {failed, #{<<"reason">> => <<"child_identity_conflict">>}}};
                true ->
                    case Child#project.status of
                        completed -> {done, child_output(Child, P, Store)};
                        failed -> {done, {failed, #{<<"child_workflow_id">> => Id}}};
                        rejected -> {done, {failed, #{<<"child_workflow_id">> => Id}}};
                        cancelled -> {done, {cancelled, #{<<"child_workflow_id">> => Id}}};
                        suspended -> {done, {uncertain, #{<<"child_workflow_id">> => Id}}};
                        _ -> {running, Child}
                    end
            end
    end.

%% Advance one planned child: submit it, or, when the step is stopping, never
%% submit it and cancel it if it is running.
act(_, _, _, _, missing, true, _) -> {cancelled, null};
act(P, T, #{command := Command}, N, missing, false, O) ->
    W = loom_workflow:metadata(P), C = maps:get(context, W),
    {loom_service, Registry, _} = maps:get(job_sup, O),
    Item = case N of none -> #{}; _ -> #{orchestrated_item => N} end,
    Options = maps:merge(O#{orchestrated_parent => P#project.id, orchestrated_step => T#task.title,
        parent_deadline => maps:get(deadline, W)}, maps:merge(Item, maps:with([traceparent, worker_build], W))),
    case loom_authorization:check(O, child_start, C, #{workflow_id => P#project.id,
            step => loom_workflow:step(P, T#task.id)}) of
        ok -> case loom_control:submit_scheduled(Registry, Options, C, Command) of
            {ok, _} -> wait;
            {error, #{code := Code}} when Code =:= forbidden; Code =:= idempotency_conflict ->
                {failed, #{<<"reason">> => atom_to_binary(Code)}};
            _ -> wait
        end;
        _ -> {failed, #{<<"reason">> => <<"child_forbidden">>}}
    end;
act(P, _, _, _, {running, Child}, true, O) ->
    _ = deliver_cancel(O, maps:get(context, loom_workflow:metadata(P)), Child), wait;
act(_, _, _, _, {running, _}, false, _) -> wait;
act(_, _, _, _, {done, Action}, _, _) -> Action.

child_output(Child, Parent, Store) ->
    Tasks = loom_store:workflow_records(Store, tasks, Child#project.id),
    Dependencies = lists:append([T#task.dependencies || T <- Tasks]),
    Output = maps:from_list([{T#task.title, loom_workflow:output(T)} || T <- Tasks,
        not lists:member(T#task.id, Dependencies)]),
    %% Parent task output is bounded independently from a potentially large child.
    Limit = min(4096, maps:get(max_output_bytes, maps:get(limits,
        maps:get(definition, loom_workflow:metadata(Parent))))),
    case iolist_size(json:encode(Output)) =< Limit of
        true -> {completed, Output};
        false -> {failed, null}
    end.

%% Submit a child named by a parent step's journaled spawn. It inherits the
%% parent's scope, deadline and budget tree and is admitted under current
%% child_start authority; nothing is submitted for an inactive parent.
submit_runtime(O, P, TaskId, Key, Command) ->
    W = loom_workflow:metadata(P), C = maps:get(context, W),
    {loom_service, Registry, _} = maps:get(job_sup, O),
    Step = loom_workflow:step(P, TaskId),
    Title = maps:get(id, Step),
    case loom_authorization:check(O, child_start, C, #{workflow_id => P#project.id, step => Step}) of
        ok ->
            Options = maps:merge(O#{orchestrated_parent => P#project.id, orchestrated_step => Title,
                orchestrated_entry => Key, parent_deadline => maps:get(deadline, W)}, maps:with([traceparent, worker_build], W)),
            loom_control:submit_scheduled(Registry, Options, C, Command);
        Error -> Error
    end.

%% Operation steps waiting on a journaled join whose children all finished, or
%% on a wait_any one of whose child branches finished.
waiting_runtime(P, O) ->
    Store = loom_services:store(O),
    Tasks = loom_store:workflow_records(Store, tasks, P#project.id),
    [{T#task.id, {join_ready, Results}} || T = #task{worker_type = operation, status = waiting_children} <- Tasks,
        #journal_entry{data = D = #{kind := join}} <- [loom_journal:waiting_entry(Store, T)],
        {ready, Results} <- [loom_journal:join_results(Store, D)]]
    ++ [{T#task.id, any_child_ready} || T = #task{worker_type = operation, status = waiting_signal} <- Tasks,
        #journal_entry{data = #{any := Branches}} <- [loom_journal:waiting_entry(Store, T)],
        loom_journal:any_child_finished(Store, Branches) =/= none].

%% Whether a step waits on a wait_any with child branches (the coordinator polls).
any_child_waiting(P, O) ->
    Store = loom_services:store(O),
    lists:any(fun(T) ->
        case loom_journal:waiting_entry(Store, T) of
            #journal_entry{data = #{any := Branches}} -> lists:any(fun(#{kind := K}) -> K =:= child end, Branches);
            _ -> false
        end
    end, [T || T = #task{worker_type = operation, status = waiting_signal} <-
        loom_store:workflow_records(Store, tasks, P#project.id)]).

%% A stopping parent cancels every runtime child it started that has not ended. This
%% is the prompt way; stop_left/2 is the one that does not fail to.
cancel_runtime(P, O) ->
    Store = loom_services:store(O), C = maps:get(context, loom_workflow:metadata(P)),
    lists:foreach(fun(Id) -> cancel_child(Store, O, C, Id, 10) end, runtime(Store, P)).

%% The runtime children of a run that have not ended. The commit that ends the run
%% (not completed) records a `run_children_stop` when there are any (loom_notify).
left(Store, P) ->
    [Id || Id <- runtime(Store, P), {ok, #project{status = S}} <- [loom_store:get(Store, projects, Id)],
        lists:member(S, [active, cancelling, held, suspended])].

%% Its delivery, repeated until every child stops: the parent's process may have died
%% before it asked, or the child could not be reached.
stop_left(#notification{project_id = Id}, O) ->
    Store = loom_services:store(O),
    case loom_store:get(Store, projects, Id) of
        {ok, P} ->
            C = maps:get(context, loom_workflow:metadata(P)),
            case [Child || Child <- left(Store, P), cancel_child(Store, O, C, Child, 1) =:= unreached] of
                [] -> {ok, #{}};
                _ -> {error, children_not_stopped}
            end;
        _ -> {error, run_not_found}
    end.

runtime(Store, P) ->
    W = loom_workflow:metadata(P),
    [Id || TaskId <- maps:values(maps:get(task_ids, W)),
        #journal_entry{data = D = #{kind := spawn, child_workflow_id := Id}} <-
            loom_store:journal_entries(Store, P#project.id, TaskId),
        %% A detached run outlives this one.
        maps:get(detached, D, false) =:= false]
        %% So does a successor once its step finished continuing; one started
        %% by a step that had not is part of the run being cancelled.
        ++ [Id || TaskId <- maps:values(maps:get(task_ids, W)),
            maps:get(TaskId, maps:get(statuses, W), undefined) =/= completed,
            #journal_entry{data = #{kind := continue, child_workflow_id := Id}} <-
                loom_store:journal_entries(Store, P#project.id, TaskId)].

%% A child or successor still starting has no coordinator yet (unavailable): ask
%% again, or it would run on. One held by flow control or suspended is cancelled
%% too; one suspended with an effect still unknown stays for an operator to settle
%% (it can do no more work: open_ancestor/1).
cancel_child(Store, O, C, Id, Tries) ->
    case loom_store:get(Store, projects, Id) of
        {ok, Child = #project{status = Status}} when Status =:= active; Status =:= held; Status =:= suspended ->
            case deliver_cancel(O, C, Child) of
                {error, #{code := unavailable}} when Tries > 1 ->
                    timer:sleep(20), cancel_child(Store, O, C, Id, Tries - 1);
                {error, #{code := unavailable}} -> unreached;
                {error, #{code := stale_revision}} -> unreached;
                _ -> ok
            end;
        _ -> ok
    end.

%% The revision keeps a later ask apart from one accepted before a restart, which
%% would otherwise only be answered again.
deliver_cancel(O, C, Child) ->
    {loom_service, Registry, _} = maps:get(job_sup, O),
    Revision = integer_to_binary(maps:get(revision, loom_workflow:metadata(Child))),
    loom_control:deliver(cancel, Registry, O, C, #{schema_version => 1, workflow_id => Child#project.id,
        command_id => <<"parent-cancel-", Revision/binary>>, reason => <<"parent_stopped">>}).
