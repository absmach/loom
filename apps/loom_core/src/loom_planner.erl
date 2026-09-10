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
    append_event(Project#project.id, plan_validated,
                 #{task_count => TaskCount, planning_context => Project#project.planning_context}).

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
            plan_with_repository(Objective, Options);
        Error ->
            Error
    end.

plan_with_repository(Objective, Options) ->
    ProjectOptions = maps:get(project_options, Options, #{}),
    SnapshotResult = case maps:is_key(repo_path, ProjectOptions) of
        true -> loom_repository_context:open(ProjectOptions);
        false -> {ok, undefined}
    end,
    case SnapshotResult of
        {error, Reason} -> {error, {repository_context_failed, Reason}};
        {ok, Snapshot} -> invoke_planner(Objective, Options, Snapshot)
    end.

invoke_planner(Objective, Options, Snapshot) ->
    Adapter = maps:get(adapter, Options, loom_planner_adapter_claude),
    AdapterOptions = maps:get(adapter_options, Options, #{}),
    ObjectiveMap = loom_objective:to_map(Objective),
    {Input, AdapterInput, Evidence} = case Snapshot of
        undefined -> {ObjectiveMap, AdapterOptions, #{}};
        _ ->
            Context = loom_repository_context:overview(Snapshot),
            {ObjectiveMap#{repository_context => Context}, AdapterOptions#{repository_snapshot => Snapshot},
             #{mode => snapshot, baseline_revision => maps:get(baseline_revision, Snapshot),
               file_count => maps:get(file_count, Context),
               instruction_files => [maps:get(path, I) || I <- maps:get(instructions, Context)]}}
    end,
    case Adapter:plan(Input, AdapterInput) of
        {ok, Graph} ->
            Current = case Snapshot of undefined -> ok; _ -> loom_repository_context:current(Snapshot) end,
            case Current of
                ok ->
                    Details = maps:merge(Evidence, maps:get(planning_context, Graph, #{})),
                    build_plan(Objective, Graph, Options#{planning_context => Details});
                {error, Reason} -> {error, {repository_context_failed, Reason}}
            end;
        {error, Reason} -> {error, {planner_adapter_failed, Reason}}
    end.

build_plan(Objective, Graph, Options) ->
    case validate_graph(Graph) of
        {ok, NormalizedTasks} ->
            MaxTasks = maps:get(max_tasks, Options, 100),
            case length(NormalizedTasks) =< MaxTasks of
                true ->
                    ProjectId = maps:get(project_id, Options, loom_store:next_id("project")),
                    Project = (build_project(ProjectId, Objective))#project{
                        planning_context = maps:get(planning_context, Options, #{})},
                    Tasks = build_tasks(Project, NormalizedTasks, Options),
                    {ok, #{objective => Objective, project => Project, tasks => Tasks, graph => Graph}};
                false ->
                    {error, {resource_infeasible, #{task_count => length(NormalizedTasks), max_tasks => MaxTasks}}}
            end;
        Error ->
            Error
    end.

validate_graph(Graph) ->
    loom_graph:validate_graph(Graph).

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
