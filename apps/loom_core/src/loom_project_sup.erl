%% Per-project supervisor. one_for_all ensures every coordinator rebuilds its
%% in-memory view when any project service restarts.
-module(loom_project_sup).

-behaviour(supervisor).

-export([start_link/2, start_link/3]).
-export([init/1]).

start_link(Project, Tasks) ->
    start_link(Project, Tasks, #{}).

start_link(Project, Tasks, Options) ->
    supervisor:start_link(?MODULE, {Project, Tasks, Options}).

init({Project, Tasks, #{profile := embedded} = Options}) ->
    case loom_workflow:metadata(Project) of
        #{definition := _} -> children(Project, Tasks, Options#{scheduler_enabled => true, merge_enabled => false, acceptance_planner => false, repair_planner => false});
        _ -> {stop, structured_workflow_required}
    end;
init({Project, Tasks, Options}) ->
    case loom_repair:valid_config(maps:get(repair_planner, Options, false)) of
        true ->
            Acceptance = maps:get(acceptance_planner, Options, false),
            Valid = loom_acceptance:valid_config(Acceptance) andalso
                (Acceptance =:= false orelse (maps:get(merge_enabled, Options, false) =:= true andalso maps:is_key(repo_path, Options))),
            case Valid of true -> children(Project, Tasks, Options); false -> {stop, invalid_acceptance_configuration} end;
        false -> {stop, invalid_repair_planner_configuration}
    end.

children(Project, Tasks, Options) ->
    SupFlags = #{strategy => one_for_all, intensity => 5, period => 10},
    TaskSupSpec = #{
        id => loom_task_sup,
        start => {loom_task_sup, start_link, []},
        restart => permanent,
        shutdown => 5000,
        type => supervisor,
        modules => [loom_task_sup]
    },
    RepositorySpec = #{
        id => loom_repo_manager,
        start => {loom_repo_manager, start_link, [Options]},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [loom_repo_manager]
    },
    WorkerSupSpec = #{
        id => loom_worker_sup,
        start => {loom_worker_sup, start_link, [unregistered]},
        restart => permanent,
        shutdown => infinity,
        type => supervisor,
        modules => [loom_worker_sup]
    },
    JobSupSpec = #{
        id => loom_job_sup,
        start => {loom_job_sup, start_link, [unregistered]},
        restart => permanent,
        shutdown => 5000,
        type => supervisor,
        modules => [loom_job_sup]
    },
    CoordinatorSpec = #{
        id => loom_project_coordinator,
        start => {loom_project_coordinator, start_link, [self(), Project, Tasks, Options#{
            acceptance_planner => maps:get(acceptance_planner, Options, false),
            repair_planner => maps:get(repair_planner, Options, false),
            auto_complete => maps:get(profile, Options, coding) =/= embedded andalso not maps:get(merge_enabled, Options, false),
            dependency_gate => case maps:get(merge_enabled, Options, false) of
                true -> integrated;
                false -> completed
            end
        }]},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [loom_project_coordinator]
    },
    SchedulerSpec = #{
        id => loom_scheduler,
        start => {loom_scheduler, start_link, [self(), Project, Options]},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [loom_scheduler]
    },
    ReviewSpec = #{
        id => loom_review_coordinator,
        start => {loom_review_coordinator, start_link, [self(), Project, Options]},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [loom_review_coordinator]
    },
    MergeSpec = #{
        id => loom_merge_coordinator,
        start => {loom_merge_coordinator, start_link, [self(), Project, Tasks, Options]},
        restart => permanent,
        shutdown => 5000,
        type => worker,
        modules => [loom_merge_coordinator]
    },
    QuestionSpec = #{
        id => loom_question_coordinator,
        start => {loom_question_coordinator, start_link, [self(), Project, Options]},
        restart => permanent, shutdown => 5000, type => worker,
        modules => [loom_question_coordinator]
    },
    RepairSpec = #{
        id => loom_repair_coordinator,
        start => {loom_repair_coordinator, start_link, [self(), Project, Options]},
        restart => permanent, shutdown => 5000, type => worker,
        modules => [loom_repair_coordinator]
    },
    AcceptanceSpec = #{
        id => loom_acceptance_coordinator,
        start => {loom_acceptance_coordinator, start_link, [self(), Project, Options]},
        restart => permanent, shutdown => 5000, type => worker,
        modules => [loom_acceptance_coordinator]
    },
    Children = case maps:get(profile, Options, coding) of
        embedded -> [TaskSupSpec, WorkerSupSpec, JobSupSpec, CoordinatorSpec, SchedulerSpec];
        coding -> [TaskSupSpec, RepositorySpec, WorkerSupSpec, JobSupSpec, CoordinatorSpec,
            SchedulerSpec, ReviewSpec, MergeSpec, QuestionSpec, RepairSpec, AcceptanceSpec]
    end,
    {ok, {SupFlags, Children}}.
