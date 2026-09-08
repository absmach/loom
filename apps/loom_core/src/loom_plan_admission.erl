-module(loom_plan_admission).

-behaviour(gen_server).

-include_lib("loom_store/include/loom_store.hrl").

-export([start_link/1, start_link/2, validate/2, submit/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

start_link(Options) ->
    gen_server:start_link(?MODULE, Options, []).

start_link(Name, Options) ->
    gen_server:start_link({local, Name}, ?MODULE, Options, []).

validate(Pid, Json) ->
    gen_server:call(Pid, {validate, Json}, infinity).

submit(Pid, Json) ->
    gen_server:call(Pid, {submit, Json}, infinity).

init(Options) ->
    process_flag(trap_exit, true),
    {ok, #{options => Options, projects => []}}.

handle_call({validate, Json}, _From, State) ->
    {reply, loom_plan:build(Json, maps:get(options, State)), State};
handle_call({submit, Json}, _From, State) ->
    Options = maps:get(options, State),
    case loom_plan:build(Json, Options) of
        {ok, Plan = #{project := Project, tasks := Tasks}} ->
            case existing_plan(maps:get(plan, Plan)) of
                {ok, Existing} -> {reply, {ok, Existing}, State};
                {error, Conflict} -> {reply, {error, Conflict}, State};
                new -> admit(Plan, Project, Tasks, Options, State)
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

%% The serialized admission process makes replay atomic within this node.
%% Stored plan identity survives admission-process restarts, but ETS is not durable.
existing_plan(Plan) ->
    Key = {maps:get(<<"requested_by">>, Plan), maps:get(<<"plan_id">>, Plan)},
    Matches = [P || P = #project{objective_document = #objective_document{raw = Raw}}
        <- loom_store:list(projects), is_map(Raw),
        {maps:get(<<"requested_by">>, Raw, undefined), maps:get(<<"plan_id">>, Raw, undefined)} =:= Key],
    case Matches of
        [] -> new;
        [P = #project{objective_document = #objective_document{raw = Plan}}] ->
            Tasks = loom_store:list_by(tasks, fun(T) -> T#task.project_id =:= P#project.id end),
            {ok, #{project => P, tasks => Tasks, plan => Plan, replayed => true}};
        _ -> {error, plan_identity_conflict}
    end.

admit(Plan, Project, Tasks, Options, State) ->
    case start_project(Project, Tasks, Options) of
        {ok, ProjectSup} ->
            log_planning_events(Project, length(Tasks)),
            Projects = case maps:get(project_manager, Options, undefined) of
                undefined -> [ProjectSup | maps:get(projects, State)];
                _ -> maps:get(projects, State)
            end,
            {reply, {ok, Plan#{project_sup => ProjectSup}}, State#{projects => Projects}};
        Error -> {reply, {error, {project_start_failed, Error}}, State}
    end.

start_project(Project, Tasks, Options) ->
    ProjectOptions = maps:get(project_options, Options, #{}),
    case maps:get(project_manager, Options, undefined) of
        undefined -> loom_project_sup:start_link(Project, Tasks, ProjectOptions);
        Manager -> Manager:start_project(Project, Tasks, ProjectOptions)
    end.

log_planning_events(Project, TaskCount) ->
    append_event(Project#project.id, plan_submitted, #{}),
    append_event(Project#project.id, plan_validated, #{task_count => TaskCount}).

append_event(ProjectId, Type, Payload) ->
    loom_store:append_event(#event{
        id = loom_store:next_event_id(),
        project_id = ProjectId,
        type = Type,
        payload = Payload,
        at = erlang:system_time(second)
    }).
