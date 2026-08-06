%% Per-project supervisor (PRD §21 ProjectSupervisor, partial — Scheduler,
%% RepositoryManager, WorkerSupervisor, ReviewCoordinator, MergeCoordinator
%% are added by later phases). one_for_all: if the TaskSupervisor dies, the
%% Coordinator's in-memory task_pids map is stale and must be rebuilt too.
-module(loom_project_sup).

-behaviour(supervisor).

-export([start_link/2, start_link/3]).
-export([init/1]).

start_link(Project, Tasks) ->
    start_link(Project, Tasks, #{}).

start_link(Project, Tasks, Options) ->
    supervisor:start_link(?MODULE, {Project, Tasks, Options}).

init({Project, Tasks, Options}) ->
    SupFlags = #{strategy => one_for_all, intensity => 5, period => 10},
    TaskSupSpec = #{
        id => loom_task_sup,
        start => {loom_task_sup, start_link, []},
        restart => permanent,
        shutdown => 5000,
        type => supervisor,
        modules => [loom_task_sup]
    },
    CoordinatorSpec = #{
        id => loom_project_coordinator,
        start => {loom_project_coordinator, start_link, [self(), Project, Tasks]},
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
    {ok, {SupFlags, [TaskSupSpec, CoordinatorSpec, SchedulerSpec, ReviewSpec]}}.
