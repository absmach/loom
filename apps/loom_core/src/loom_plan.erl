-module(loom_plan).
-include_lib("loom_store/include/loom_store.hrl").
-export([decode/1, build/2]).

%% JSON keys remain binaries: never intern untrusted input as atoms.
decode(Input) when is_binary(Input), byte_size(Input) =< 1048576 ->
    Push = fun(Key, Value, Acc) ->
        case lists:keymember(Key, 1, Acc) of
            true -> error(duplicate_json_key);
            false -> [{Key, Value} | Acc]
        end
    end,
    try json:decode(Input, undefined, #{object_push => Push}) of
        {Map, _, Rest} when is_map(Map) ->
            case string:trim(Rest) of
                <<>> -> {ok, Map};
                _ -> {error, invalid_json}
            end;
        _ -> {error, plan_must_be_object}
    catch
        error:duplicate_json_key -> {error, duplicate_json_key};
        error:_ -> {error, invalid_json}
    end;
decode(Input) when is_binary(Input) -> {error, plan_too_large};
decode(_) -> {error, plan_must_be_json}.

build(Input, Options) ->
    case decode(Input) of
        {ok, Plan} -> validate(Plan, Options);
        Error -> Error
    end.

validate(Plan, Options) ->
    Allowed = [<<"schema_version">>, <<"plan_id">>, <<"revision">>, <<"objective">>,
               <<"requested_by">>, <<"tasks">>],
    case {maps:get(<<"schema_version">>, Plan, undefined),
          maps:get(<<"revision">>, Plan, undefined),
          maps:keys(Plan) -- Allowed} of
        {1, 1, []} -> validate_fields(Plan, Options);
        {1, 1, Unknown} -> {error, {unsupported_plan_fields, Unknown}};
        {1, _, _} -> {error, initial_revision_must_be_one};
        _ -> {error, unsupported_schema_version}
    end.

validate_fields(Plan, Options) ->
    Required = [<<"plan_id">>, <<"objective">>, <<"requested_by">>],
    Invalid = [K || K <- Required,
        not (is_binary(maps:get(K, Plan, undefined)) andalso
             byte_size(maps:get(K, Plan)) > 0)],
    case Invalid of
        [] -> validate_tasks(Plan, Options);
        _ -> {error, {invalid_plan_fields, Invalid}}
    end.

validate_tasks(Plan, Options) ->
    case loom_graph:validate_graph(Plan) of
        {ok, Tasks} ->
            MaxTasks = maps:get(max_tasks, Options, 100),
            Allowed = [<<"id">>, <<"title">>, <<"description">>, <<"dependencies">>,
                       <<"acceptance_criteria">>, <<"priority">>, <<"expected_files">>],
            Unknown = lists:usort(lists:append([maps:keys(T) -- Allowed ||
                T <- maps:get(<<"tasks">>, Plan)])),
            case {length(Tasks) =< MaxTasks, Unknown} of
                {false, _} -> {error, {resource_infeasible,
                    #{task_count => length(Tasks), max_tasks => MaxTasks}}};
                {true, []} -> materialize(Plan, Tasks, Options);
                {true, _} -> {error, {unsupported_task_fields, Unknown}}
            end;
        Error -> Error
    end.

materialize(Plan, Tasks, Options) ->
    Objective = #objective_document{
        objective = maps:get(<<"objective">>, Plan),
        requested_by = maps:get(<<"requested_by">>, Plan), raw = Plan},
    ProjectId = maps:get(project_id, Options, loom_store:next_id("project")),
    Project = build_project(ProjectId, Objective),
    {ok, #{project => Project, tasks => build_tasks(Project, Tasks, Options),
           plan => Plan}}.

build_project(ProjectId, Objective) ->
    #project{
        id = ProjectId,
        objective_document = Objective,
        requested_by = Objective#objective_document.requested_by,
        autonomy_level = Objective#objective_document.autonomy_level,
        created_at = erlang:system_time(second)
    }.

build_tasks(Project, PlannedTasks, Options) ->
    ProjectId = Project#project.id,
    IdMap = maps:from_list([
        {maps:get(id, Task), qualify_id(ProjectId, maps:get(id, Task))}
     || Task <- PlannedTasks
    ]),
    [#task{
        id = maps:get(maps:get(id, Planned), IdMap),
        project_id = ProjectId,
        title = maps:get(title, Planned),
        description = maps:get(description, Planned),
        acceptance_criteria = maps:get(acceptance_criteria, Planned),
        dependencies = [maps:get(Dependency, IdMap) || Dependency <- maps:get(dependencies, Planned)],
        priority = maps:get(priority, Planned),
        expected_files = maps:get(expected_files, Planned),
        worker_type = maps:get(worker_type, Options, opencode),
        timeout = maps:get(task_timeout, Options, 1800000),
        retry_policy = #{max_attempts => maps:get(max_attempts, Options, 3), attempts => 0},
        requested_by = Project#project.requested_by,
        autonomy_level = Project#project.autonomy_level
    } || Planned <- PlannedTasks].

qualify_id(ProjectId, TaskId) ->
    <<(to_binary(ProjectId))/binary, "/", TaskId/binary>>.

to_binary(Value) when is_binary(Value) -> Value;
to_binary(Value) when is_list(Value) -> unicode:characters_to_binary(Value);
to_binary(Value) when is_atom(Value) -> atom_to_binary(Value).
