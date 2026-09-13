-module(loom_project_sup_sup).

-behaviour(supervisor).

-include_lib("loom_store/include/loom_store.hrl").

-export([start_link/0, start_project/3, project_pid/1, projects/0, reconcile_from_store/1]).
-export([init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

start_project(Project, Tasks, Options) ->
    ProjectId = Project#project.id,
    Spec = #{
        id => {loom_project, ProjectId},
        start => {loom_project_sup, start_link, [Project, Tasks, Options]},
        restart => permanent,
        shutdown => infinity,
        type => supervisor,
        modules => [loom_project_sup]
    },
    supervisor:start_child(?MODULE, Spec).

project_pid(ProjectId) ->
    case lists:keyfind({loom_project, ProjectId}, 1, supervisor:which_children(?MODULE)) of
        {{loom_project, ProjectId}, Pid, supervisor, _} when is_pid(Pid) -> {ok, Pid};
        _ -> {error, not_found}
    end.

projects() ->
    [{ProjectId, Pid} || {{loom_project, ProjectId}, Pid, supervisor, _} <- supervisor:which_children(?MODULE),
        is_pid(Pid)].

init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 10, period => 10}, []}}.

%% Called once at node boot, after this supervisor is already up with zero
%% children (not from inside init/1: building the children list there would
%% make one project's startup failure abort this whole supervisor's init,
%% all-or-nothing, instead of failing that one project in isolation). Every
%% project this finds already exists in the store, so
%% loom_project_coordinator's restart guard does the actual work — starting
%% one just re-runs the exact same "stop as interrupted, preserve evidence,
%% replay nothing" logic a same-node restart already goes through.
reconcile_from_store(ProjectOptions) ->
    Projects = [P || P <- loom_store:list(projects),
                      loom_project_coordinator:needs_restart_reconciliation(P)],
    lists:foreach(fun(Project) -> reconcile_project(Project, ProjectOptions) end, Projects),
    ok.

reconcile_project(Project, ProjectOptions) ->
    case start_project(Project, [], ProjectOptions) of
        {ok, _Pid} -> ok;
        {error, Reason} -> log_reconciliation_failure(Project, Reason)
    end.

log_reconciliation_failure(Project, Reason) ->
    _ = loom_store:append_event(#event{
        id = loom_store:next_event_id(),
        project_id = Project#project.id,
        type = project_reconciliation_failed,
        payload = #{reason => Reason},
        at = erlang:system_time(second)
    }),
    ok.
