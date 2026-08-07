-module(loom_project_sup_sup).

-behaviour(supervisor).

-include_lib("loom_store/include/loom_store.hrl").

-export([start_link/0, start_project/3, project_pid/1, projects/0]).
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
