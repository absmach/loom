%% Native child orchestration. Intent is committed before child submission;
%% deterministic command identity resolves lost replies without duplicate children.
-module(loom_children).
-include_lib("loom_store/include/loom_store.hrl").
-export([tick/2, authority/2, open_ancestor/1, operations/1, size/1, check_submission/2,
    submit_runtime/5, cancel_runtime/2, waiting_runtime/2]).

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
            true = Parent#project.status =:= active andalso erlang:system_time(millisecond) < maps:get(deadline, PW),
            ok;
        {ok, ParentId} ->
            {ok, Parent} = loom_store:get(Store, projects, ParentId),
            PW = loom_workflow:metadata(Parent),
            Step = maps:get(orchestrated_step, W), Task = maps:get(Step, maps:get(task_ids, PW)),
            #{workflow_id := ChildId, command := Command} = maps:get(Task, maps:get(children, PW)),
            true = ChildId =:= P#project.id andalso Command =:= maps:get(submission, W),
            true = maps:get(scope, maps:get(context, PW)) =:= maps:get(scope, maps:get(context, W)),
            true = Parent#project.status =:= active andalso
                maps:get(Task, maps:get(statuses, PW)) =:= waiting_child andalso
                erlang:system_time(millisecond) < maps:get(deadline, PW),
            ok
    end.

operations(Definition) ->
    {#{steps := Steps}, _} = loom_loop:expand(Definition),
    lists:append([case S of
        #{kind := operation, operation := N, operation_version := V, spawn := #{definitions := Defs}} ->
            [{maps:get(id, S), {N, V}} | lists:append([operations(D) || #{definition := D} <- Defs])];
        #{kind := operation, operation := N, operation_version := V} -> [{maps:get(id, S), {N, V}}];
        #{kind := child, definition := Child} -> operations(Child);
        _ -> []
    end || S <- Steps]).
size(Definition) -> size(Definition, 0).
size(Definition, Depth) ->
    {#{steps := Steps}, _} = loom_loop:expand(Definition),
    Children = [size(D, Depth + 1) || #{kind := child, definition := D} <- Steps],
    {length(Steps) + lists:sum([N || {N, _, _} <- Children]),
        length(Children) + lists:sum([N || {_, N, _} <- Children]),
        lists:max([Depth | [N || {_, _, N} <- Children]])}.

authority(P, O) ->
    Ancestors = tl(loom_call_usage:ancestors(loom_services:store(O), P)),
    case lists:all(fun(A) -> open_ancestor(A) andalso
        erlang:system_time(millisecond) < maps:get(deadline, loom_workflow:metadata(A)) end, Ancestors) of
        true -> ok;
        false -> loom_workflow:error_result(parent_not_active)
    end.

tick(P, O) ->
    Store = loom_services:store(O),
    Tasks = [T || T = #task{worker_type = child, status = waiting_child} <-
        loom_store:workflow_records(Store, tasks, P#project.id)],
    lists:filtermap(fun(T) ->
        case child(T, O) of wait -> false; Action -> {true, {T#task.id, Action}} end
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
                {error, #{code := forbidden}} -> {failed, #{<<"reason">> => <<"child_forbidden">>}};
                _ -> wait
            end;
        {ok, I} -> observe(P, T, I, O)
    end.

intent(P, T, O) ->
    Store = loom_services:store(O), C = maps:get(context, loom_workflow:metadata(P)),
    Step = loom_workflow:step(P, T#task.id),
    loom_store:authorized_transaction(Store,
        fun() -> loom_store:get(Store, projects, P#project.id) end,
        fun({ok, Current}) -> loom_authorization:check(O, child_start, C,
            #{workflow_id => Current#project.id, step => Step}) end,
        fun({ok, Current}) ->
            W = loom_workflow:metadata(Current), Children = maps:get(children, W, #{}),
            case {Current#project.status, maps:find(T#task.id, Children)} of
                {active, error} ->
                    CommandId = <<"child-", (binary:encode_hex(crypto:hash(sha256,
                        term_to_binary({P#project.id, T#task.id})), lowercase))/binary>>,
                    Command = #{schema_version => 1, command_id => CommandId, host_run_id => CommandId,
                        definition => maps:get(definition, Step), input => maps:get(input, Step)},
                    Id = loom_workflow:id(maps:get(instance_id, O), maps:get(scope, C), CommandId),
                    I = #{workflow_id => Id, command => Command},
                    Next = Current#project{planning_context = #{workflow => W#{children => Children#{T#task.id => I}}}},
                    Saved = loom_workflow:save(Next, maps:get(statuses, W), O, child_planned,
                        #{<<"step_id">> => T#task.title, <<"child_workflow_id">> => Id}),
                    {ok, Saved};
                _ -> {ok, Current}
            end
        end).

observe(P, T, #{workflow_id := Id, command := Command}, O) ->
    Store = loom_services:store(O), W = loom_workflow:metadata(P), C = maps:get(context, W),
    {loom_service, Registry, _} = maps:get(job_sup, O),
    case loom_store:get(Store, projects, Id) of
        {error, not_found} when P#project.status =/= active -> {cancelled, null};
        {error, not_found} ->
            Options = maps:merge(O#{orchestrated_parent => P#project.id, orchestrated_step => T#task.title,
                parent_deadline => maps:get(deadline, W)}, maps:with([traceparent], W)),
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
        {ok, Child} ->
            CW = loom_workflow:metadata(Child),
            case maps:get(orchestrated_parent, CW, none) =:= P#project.id andalso
                    maps:get(orchestrated_step, CW, none) =:= T#task.title of
                false -> {failed, #{<<"reason">> => <<"child_identity_conflict">>}};
                true ->
                    case Child#project.status of
                        completed -> child_output(Child, P, Store);
                        failed -> {failed, #{<<"child_workflow_id">> => Id}};
                        rejected -> {failed, #{<<"child_workflow_id">> => Id}};
                        cancelled -> {cancelled, #{<<"child_workflow_id">> => Id}};
                        suspended -> {uncertain, #{<<"child_workflow_id">> => Id}};
                        _ when P#project.status =/= active ->
                            Cancel = #{schema_version => 1, workflow_id => Id,
                                command_id => <<"parent-cancel-", (integer_to_binary(maps:get(revision, CW)))/binary>>,
                                expected_revision => maps:get(revision, CW), reason => <<"parent_stopped">>},
                            _ = loom_control:cancel_child(Registry, O, C, Cancel), wait;
                        _ -> wait
                    end
            end
    end.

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
                orchestrated_entry => Key, parent_deadline => maps:get(deadline, W)}, maps:with([traceparent], W)),
            loom_control:submit_scheduled(Registry, Options, C, Command);
        Error -> Error
    end.

%% Operation steps waiting on a journaled join whose children all finished.
waiting_runtime(P, O) ->
    Store = loom_services:store(O),
    [{T#task.id, {join_ready, Results}} || T = #task{worker_type = operation, status = waiting_children} <-
        loom_store:workflow_records(Store, tasks, P#project.id),
        #journal_entry{data = D = #{kind := join}} <- [loom_journal:waiting_entry(Store, T)],
        {ready, Results} <- [loom_journal:join_results(Store, D)]].

%% A stopping parent cancels every runtime child it started that is still active.
cancel_runtime(P, O) ->
    Store = loom_services:store(O), W = loom_workflow:metadata(P), C = maps:get(context, W),
    {loom_service, Registry, _} = maps:get(job_sup, O),
    Children = [Id || TaskId <- maps:values(maps:get(task_ids, W)),
        #journal_entry{data = #{kind := spawn, child_workflow_id := Id}} <-
            loom_store:journal_entries(Store, P#project.id, TaskId)],
    lists:foreach(fun(Id) ->
        case loom_store:get(Store, projects, Id) of
            {ok, Child = #project{status = active}} ->
                CW = loom_workflow:metadata(Child),
                Cancel = #{schema_version => 1, workflow_id => Id,
                    command_id => <<"parent-cancel-", (integer_to_binary(maps:get(revision, CW)))/binary>>,
                    expected_revision => maps:get(revision, CW), reason => <<"parent_stopped">>},
                _ = loom_control:cancel_child(Registry, O, C, Cancel);
            _ -> ok
        end
    end, Children).
