%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_project_sup_sup).

-behaviour(supervisor).

-include_lib("loom_store/include/loom_store.hrl").

-export([start_link/0, start_project/3, project_pid/1, projects/0, reconcile_from_store/1]).
-export([start_link/1, start_project/4, project_pid/2, projects/1, reconcile_from_store/2]).
-export([init/1, stop_project/2, reconcile_project/4]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

start_link(unregistered) -> supervisor:start_link(?MODULE, []).

start_project(Project, Tasks, Options) -> start_project(?MODULE, Project, Tasks, Options).
start_project(Server, Project, Tasks, Options0) ->
    ProjectId = Project#project.id,
    %% Where a run came from (its parent, predecessor, schedule, ...) is recorded
    %% in its metadata when it is submitted. Its process keeps only the instance
    %% options, so runs it starts in turn never inherit that lineage, and a run
    %% behaves the same before and after a restart.
    Options = maps:without(lineage_options(), Options0),
    Spec = #{
        id => {loom_project, ProjectId},
        start => {loom_project_sup, start_link, [Project, Tasks, Options]},
        %% A run that crashes past its own supervisor's restarts must not use up
        %% this one's, which are every run's: loom_run_keeper starts it again.
        restart => temporary,
        shutdown => infinity,
        type => supervisor,
        modules => [loom_project_sup]
    },
    supervisor:start_child(Server, Spec).

lineage_options() ->
    [orchestrated_parent, orchestrated_step, orchestrated_entry, orchestrated_item, parent_deadline,
     continued_from, handles_failure_of, compensates, replayed_from, schedule, called_by, started_by].

stop_project(Server, ProjectId) ->
    Id = {loom_project, ProjectId},
    case supervisor:terminate_child(Server, Id) of
        ok -> ok;
        {error, not_found} -> ok;
        Error -> Error
    end.

project_pid(ProjectId) -> project_pid(?MODULE, ProjectId).
project_pid(Server, ProjectId) ->
    case lists:keyfind({loom_project, ProjectId}, 1, supervisor:which_children(Server)) of
        {{loom_project, ProjectId}, Pid, supervisor, _} when is_pid(Pid) -> {ok, Pid};
        _ -> {error, not_found}
    end.

projects() -> projects(?MODULE).
projects(Server) ->
    [{ProjectId, Pid} || {{loom_project, ProjectId}, Pid, supervisor, _} <- supervisor:which_children(Server),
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
reconcile_from_store(ProjectOptions) -> reconcile_from_store(?MODULE, ProjectOptions).
reconcile_from_store(Server, ProjectOptions) ->
    reconcile_pages(Server, ProjectOptions, first).

reconcile_pages(Server, ProjectOptions, After) ->
    {Rows, Next} = loom_store:recovery_page(loom_services:store(ProjectOptions), After, 128),
    Projects = [P || P <- Rows, loom_project_coordinator:needs_restart_reconciliation(P)],
    lists:foreach(fun(Project) -> reconcile_project(Server, Project, ProjectOptions, true) end, Projects),
    case Next of done -> ok; _ -> reconcile_pages(Server, ProjectOptions, Next) end.

%% `Record`: note a failure in the run's events (the first, not every retry).
reconcile_project(Server, Project, ProjectOptions, Record) ->
    case start_project(Server, Project, [], ProjectOptions) of
        {ok, _Pid} -> ok;
        %% Recovery repeated after a store hiccup finds runs it already started.
        {error, {already_started, _}} -> ok;
        {error, Reason} -> log_reconciliation_failure(ProjectOptions, Project, Reason, Record)
    end.

%% The reason may be any term (an exit with a stack); store a bounded summary
%% so one run that cannot be recovered never stops the others.
log_reconciliation_failure(_, Project, Reason, false) ->
    logger:error("loom: recovering run ~ts failed: ~tp", [Project#project.id, Reason]);
log_reconciliation_failure(ProjectOptions, Project, Reason, true) ->
    logger:error("loom: recovering run ~ts failed: ~tp", [Project#project.id, Reason]),
    Summary = unicode:characters_to_binary(io_lib:format("~0tP", [Reason, 12])),
    _ = loom_store:append_event(loom_services:store(ProjectOptions), #event{
        id = loom_store:next_event_id(loom_services:store(ProjectOptions)),
        project_id = Project#project.id,
        type = project_reconciliation_failed,
        payload = #{reason => unicode:characters_to_binary(string:slice(Summary, 0, 2000))},
        at = (loom_clock:now_ms() div 1000)
    }),
    ok.
