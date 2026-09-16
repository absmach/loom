-module(loom_code_graph).
-export([validate_graph/1, validate_dependencies/1]).

%% Shared topology validation. Domain-specific schemas are checked by callers;
%% this entry point needs only identity and dependencies, not coding metadata.
validate_dependencies(Tasks) when is_list(Tasks), Tasks =/= [] ->
    case valid_dependency_tasks(Tasks) of
        true -> validate_structure(Tasks);
        false -> {error, {invalid_graph, [invalid_task_dependencies]}}
    end;
validate_dependencies(_) ->
    {error, {invalid_graph, [tasks_must_be_nonempty_list]}}.

valid_dependency_tasks([]) -> true;
valid_dependency_tasks([#{id := Id, dependencies := Dependencies} | Rest]) ->
    required_binary(id, Id) =:= [] andalso
        binary_list(dependencies, Dependencies) =:= [] andalso
        valid_dependency_tasks(Rest);
valid_dependency_tasks(_) -> false.

validate_graph(Graph) when is_map(Graph) ->
    case map_get(Graph, tasks, undefined) of
        Tasks when is_list(Tasks), Tasks =/= [] ->
            case normalize_tasks(Tasks, []) of
                {ok, Normalized} -> validate_structure(Normalized);
                Error -> Error
            end;
        _ ->
            {error, {invalid_graph, [tasks_must_be_nonempty_list]}}
    end;
validate_graph(_) ->
    {error, {invalid_graph, [graph_must_be_map]}}.

normalize_tasks([], Acc) ->
    {ok, lists:reverse(Acc)};
normalize_tasks([Task | Rest], Acc) when is_map(Task) ->
    case normalize_task(Task) of
        {ok, Normalized} -> normalize_tasks(Rest, [Normalized | Acc]);
        Error -> Error
    end;
normalize_tasks(_, _) ->
    {error, {invalid_graph, [task_must_be_map]}}.

normalize_task(Task) ->
    Id = map_get(Task, id, undefined),
    Title = map_get(Task, title, undefined),
    Description = map_get(Task, description, undefined),
    Acceptance = map_get(Task, acceptance_criteria, undefined),
    Dependencies = map_get(Task, dependencies, undefined),
    ExpectedFiles = map_get(Task, expected_files, []),
    Priority = normalize_priority(map_get(Task, priority, normal)),
    Errors = lists:flatten([
        required_binary(id, Id),
        required_binary(title, Title),
        required_binary(description, Description),
        binary_list(acceptance_criteria, Acceptance),
        binary_list(dependencies, Dependencies),
        binary_list(expected_files, ExpectedFiles),
        case Priority of invalid -> [invalid_priority]; _ -> [] end
    ]),
    case Errors of
        [] -> {ok, #{
            id => Id,
            title => Title,
            description => Description,
            acceptance_criteria => Acceptance,
            dependencies => Dependencies,
            expected_files => ExpectedFiles,
            priority => Priority
        }};
        _ -> {error, {invalid_graph, [{task, Id, Errors}]}}
    end.

validate_structure(Tasks) ->
    Ids = [maps:get(id, Task) || Task <- Tasks],
    DuplicateIds = duplicates(Ids),
    Unknown = lists:usort([
        Dependency
     || Task <- Tasks,
        Dependency <- maps:get(dependencies, Task),
        not lists:member(Dependency, Ids)
    ]),
    SelfDependencies = [
        maps:get(id, Task)
     || Task <- Tasks,
        lists:member(maps:get(id, Task), maps:get(dependencies, Task))
    ],
    Errors0 = [],
    Errors1 = add_error(DuplicateIds =/= [], {duplicate_task_ids, DuplicateIds}, Errors0),
    Errors2 = add_error(Unknown =/= [], {unknown_dependencies, Unknown}, Errors1),
    Errors3 = add_error(SelfDependencies =/= [], {self_dependencies, SelfDependencies}, Errors2),
    Deps = maps:from_list([{maps:get(id, Task), maps:get(dependencies, Task)} || Task <- Tasks]),
    Errors4 = add_error(Errors3 =:= [] andalso not acyclic(Deps), cyclic_dependencies, Errors3),
    case Errors4 of
        [] -> {ok, Tasks};
        _ -> {error, {invalid_graph, lists:reverse(Errors4)}}
    end.

acyclic(Deps) when map_size(Deps) =:= 0 ->
    true;
acyclic(Deps) ->
    Ready = [Id || {Id, TaskDeps} <- maps:to_list(Deps), TaskDeps =:= []],
    case Ready of
        [] -> false;
        _ ->
            Remaining = maps:without(Ready, Deps),
            Reduced = maps:map(fun(_Id, TaskDeps) -> TaskDeps -- Ready end, Remaining),
            acyclic(Reduced)
    end.

map_get(Map, Key, Default) ->
    maps:get(Key, Map, maps:get(atom_to_binary(Key), Map, Default)).

required_binary(_Name, Value) when is_binary(Value), byte_size(Value) > 0 -> [];
required_binary(Name, _Value) -> [{Name, must_be_nonempty_binary}].

binary_list(_Name, Value) when is_list(Value) ->
    case nonempty_binaries(Value) of
        true -> [];
        false -> [list_items_must_be_nonempty_binaries]
    end;
binary_list(Name, _Value) -> [{Name, must_be_list}].

nonempty_binaries([]) -> true;
nonempty_binaries([Item | Rest]) when is_binary(Item), byte_size(Item) > 0 ->
    nonempty_binaries(Rest);
nonempty_binaries(_) -> false.

normalize_priority(critical) -> critical;
normalize_priority(high) -> high;
normalize_priority(normal) -> normal;
normalize_priority(low) -> low;
normalize_priority(<<"critical">>) -> critical;
normalize_priority(<<"high">>) -> high;
normalize_priority(<<"normal">>) -> normal;
normalize_priority(<<"low">>) -> low;
normalize_priority(_) -> invalid.

duplicates(Ids) ->
    lists:usort([Id || Id <- Ids, length([Seen || Seen <- Ids, Seen =:= Id]) > 1]).

add_error(true, Error, Errors) -> [Error | Errors];
add_error(false, _Error, Errors) -> Errors.
