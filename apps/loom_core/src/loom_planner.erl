-module(loom_planner).

-behaviour(gen_server).

-include_lib("loom_store/include/loom_store.hrl").

-export([start_link/1, start_link/2, plan/2, plan_and_start/2, validate_graph/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

start_link(Options) ->
    gen_server:start_link(?MODULE, Options, []).

start_link(Name, Options) ->
    gen_server:start_link({local, Name}, ?MODULE, Options, []).

plan(Pid, Markdown) ->
    gen_server:call(Pid, {plan, Markdown}, infinity).

plan_and_start(Pid, Markdown) ->
    gen_server:call(Pid, {plan_and_start, Markdown}, infinity).

init(Options) ->
    process_flag(trap_exit, true),
    {ok, #{options => Options, projects => []}}.

handle_call({plan, Markdown}, _From, State) ->
    {reply, do_plan(Markdown, maps:get(options, State)), State};
handle_call({plan_and_start, Markdown}, _From, State) ->
    Options = maps:get(options, State),
    case do_plan(Markdown, Options) of
        {ok, Plan = #{project := Project, tasks := Tasks}} ->
            log_planning_events(Project, length(Tasks)),
            case start_project(Project, Tasks, Options) of
                {ok, ProjectSup} ->
                    Projects1 = case maps:get(project_manager, Options, undefined) of
                        undefined -> [ProjectSup | maps:get(projects, State)];
                        _ -> maps:get(projects, State)
                    end,
                    {reply, {ok, Plan#{project_sup => ProjectSup}}, State#{projects => Projects1}};
                Error ->
                    {reply, {error, {project_start_failed, Error}}, State}
            end;
        Error ->
            {reply, Error, State}
    end;
handle_call(_Message, _From, State) ->
    {reply, {error, unknown_call}, State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info({'EXIT', ProjectSup, _Reason}, State) ->
    {noreply, State#{projects => lists:delete(ProjectSup, maps:get(projects, State))}};
handle_info(_Message, State) ->
    {noreply, State}.

terminate(_Reason, State) ->
    lists:foreach(
        fun(ProjectSup) -> _ = catch gen_server:stop(ProjectSup, shutdown, 5000) end,
        maps:get(projects, State)
    ),
    ok.

start_project(Project, Tasks, Options) ->
    ProjectOptions = maps:get(project_options, Options, #{}),
    case maps:get(project_manager, Options, undefined) of
        undefined -> loom_project_sup:start_link(Project, Tasks, ProjectOptions);
        Manager -> Manager:start_project(Project, Tasks, ProjectOptions)
    end.

log_planning_events(Project, TaskCount) ->
    append_event(Project#project.id, objective_intake_submitted, #{}),
    append_event(Project#project.id, plan_validated, #{task_count => TaskCount}).

append_event(ProjectId, Type, Payload) ->
    loom_store:append_event(#event{
        id = loom_store:next_event_id(),
        project_id = ProjectId,
        type = Type,
        payload = Payload,
        at = erlang:system_time(second)
    }).

do_plan(Markdown, Options) ->
    case loom_objective:parse(Markdown) of
        {ok, Objective} ->
            Adapter = maps:get(adapter, Options, loom_planner_adapter_claude),
            AdapterOptions = maps:get(adapter_options, Options, #{}),
            case Adapter:plan(loom_objective:to_map(Objective), AdapterOptions) of
                {ok, Graph} -> build_plan(Objective, Graph, Options);
                {error, Reason} -> {error, {planner_adapter_failed, Reason}}
            end;
        Error ->
            Error
    end.

build_plan(Objective, Graph, Options) ->
    case validate_graph(Graph) of
        {ok, NormalizedTasks} ->
            MaxTasks = maps:get(max_tasks, Options, 100),
            case length(NormalizedTasks) =< MaxTasks of
                true ->
                    ProjectId = maps:get(project_id, Options, loom_store:next_id("project")),
                    Project = build_project(ProjectId, Objective),
                    Tasks = build_tasks(Project, NormalizedTasks, Options),
                    {ok, #{objective => Objective, project => Project, tasks => Tasks, graph => Graph}};
                false ->
                    {error, {resource_infeasible, #{task_count => length(NormalizedTasks), max_tasks => MaxTasks}}}
            end;
        Error ->
            Error
    end.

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

map_get(Map, Key, Default) ->
    maps:get(Key, Map, maps:get(atom_to_binary(Key), Map, Default)).

required_binary(_Name, Value) when is_binary(Value), byte_size(Value) > 0 -> [];
required_binary(Name, _Value) -> [{Name, must_be_nonempty_binary}].

binary_list(_Name, Value) when is_list(Value) ->
    case lists:all(fun(Item) -> is_binary(Item) andalso byte_size(Item) > 0 end, Value) of
        true -> [];
        false -> [list_items_must_be_nonempty_binaries]
    end;
binary_list(Name, _Value) -> [{Name, must_be_list}].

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

to_binary(Value) when is_binary(Value) -> Value;
to_binary(Value) when is_list(Value) -> unicode:characters_to_binary(Value);
to_binary(Value) when is_atom(Value) -> atom_to_binary(Value).
