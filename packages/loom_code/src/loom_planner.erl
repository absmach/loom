-module(loom_planner).

-behaviour(gen_server).

-include("loom_code_store.hrl").

-export([start_link/1, start_link/2, plan/2, plan_and_start/2, validate_graph/1,
         answer_intake/5, cancel_intake/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

start_link(Options) ->
    gen_server:start_link(?MODULE, Options, []).

start_link(Name, Options) ->
    gen_server:start_link({local, Name}, ?MODULE, Options, []).

plan(Pid, Markdown) ->
    gen_server:call(Pid, {plan, Markdown}, infinity).

plan_and_start(Pid, Markdown) ->
    gen_server:call(Pid, {plan_and_start, Markdown}, infinity).

answer_intake(Pid, Id, Round, Answer, Actor) ->
    gen_server:call(Pid, {answer_intake, Id, Round, Answer, Actor}, infinity).
cancel_intake(Pid, Id, Actor) -> gen_server:call(Pid, {cancel_intake, Id, Actor}, infinity).

init(Options) ->
    process_flag(trap_exit, true),
    Rounds = maps:get(max_clarification_rounds, Options, 3),
    Intakes = maps:get(max_intakes, Options, 100),
    case is_integer(Rounds) andalso Rounds > 0 andalso Rounds =< 10 andalso
         is_integer(Intakes) andalso Intakes > 0 andalso Intakes =< 1000 of
        true -> {ok, #{options => Options, projects => []}};
        false -> {stop, invalid_intake_limits}
    end.

handle_call({plan, Markdown}, _From, State) ->
    submit(preview, Markdown, State);
handle_call({plan_and_start, Markdown}, _From, State) ->
    submit(start, Markdown, State);
handle_call({answer_intake, Id, Round, Answer, Actor}, _From, State) ->
    case loom_intake:answer(Id, Round, Answer, Actor) of
        {resume, I} -> resume_intake(I, State);
        Reply -> {reply, Reply, State}
    end;
handle_call({cancel_intake, Id, Actor}, _From, State) ->
    {reply, loom_intake:cancel(Id, Actor), State};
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
        fun(ProjectSup) -> try gen_server:stop(ProjectSup, shutdown, 5000) catch _:_ -> ok end end,
        maps:get(projects, State)
    ),
    ok.

submit(Mode, Markdown, State) ->
    Options = maps:get(options, State),
    case safe_plan(Markdown, Options) of
        {clarification, Objective, Question, Evidence} ->
            {reply, loom_intake:create(Objective, Mode, Question, Evidence, Options), State};
        Result ->
            {Reply, Next} = finish_plan(Mode, Result, Options, State),
            {reply, Reply, Next}
    end.

resume_intake(I, State) ->
    Objective = (I#intake.objective)#objective_document{clarifications = I#intake.answers},
    Options = (I#intake.options)#{intake_id => I#intake.id},
    case safe_plan(Objective, Options) of
        {clarification, _, Question, Evidence} ->
            {reply, loom_intake:pause(I, Question, Evidence), State};
        Result ->
            Prepared = case Result of {ok, Candidate} -> loom_intake:prepare(I, Candidate); _ -> I end,
            {Reply, Next} = finish_plan(I#intake.mode, Result, Options, State),
            Saved = case Reply of
                {ok, Plan} -> loom_intake:complete(Prepared, Plan);
                {error, Reason} -> loom_intake:fail(Prepared, Reason)
            end,
            {reply, Saved, Next}
    end.

safe_plan(Input, Options) ->
    try do_plan(Input, Options)
    catch _:_ -> {error, planner_failed} end.

finish_plan(preview, Result, _Options, State) -> {Result, State};
finish_plan(start, {ok, Plan = #{project := Project, tasks := Tasks}}, Options, State) ->
    log_planning_events(Project, length(Tasks)),
    case start_project(Project, Tasks, Options) of
        {ok, ProjectSup} ->
            Projects = case maps:get(project_manager, Options, undefined) of
                undefined -> [ProjectSup | maps:get(projects, State)];
                _ -> maps:get(projects, State)
            end,
            {{ok, Plan#{project_sup => ProjectSup}}, State#{projects => Projects}};
        Error -> {{error, {project_start_failed, Error}}, State}
    end;
finish_plan(_, Error, _, State) -> {Error, State}.

start_project(Project, Tasks, Options) ->
    ProjectOptions = maps:get(project_options, Options, #{}),
    case maps:get(project_manager, Options, undefined) of
        undefined -> loom_code_project_sup:start_link(Project, Tasks, ProjectOptions);
        Manager -> Manager:start_project(Project, Tasks, ProjectOptions)
    end.

log_planning_events(Project, TaskCount) ->
    append_event(Project#project.id, objective_intake_submitted, #{}),
    append_event(Project#project.id, plan_validated,
                 #{task_count => TaskCount, planning_context => Project#project.planning_context}).

append_event(ProjectId, Type, Payload) ->
    loom_code_store:append_event(#event{
        id = loom_code_store:next_event_id(),
        project_id = ProjectId,
        type = Type,
        payload = Payload,
        at = erlang:system_time(second)
    }).

do_plan(Objective = #objective_document{}, Options) -> plan_with_repository(Objective, Options);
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
                    Details0 = maps:merge(Evidence, maps:get(planning_context, Graph, #{})),
                    Details = case maps:find(intake_id, Options) of
                        {ok, Id} -> Details0#{intake_id => Id};
                        error -> Details0
                    end,
                    case loom_intake:question(Graph) of
                        none -> build_plan(Objective, Graph, Options#{planning_context => Details});
                        {ok, Question} -> {clarification, Objective, Question, Details};
                        Error -> Error
                    end;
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
                    ProjectId = maps:get(project_id, Options, loom_code_store:next_id("project")),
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
    loom_code_graph:validate_graph(Graph).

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
