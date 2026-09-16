%%%-------------------------------------------------------------------
%% @doc loom public API
%% @end
%%%-------------------------------------------------------------------

-module(loom_code_app).

-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    Result = loom_code_sup:start_link(),
    case Result of
        {ok, _Pid} -> ok = reconcile_projects();
        _ -> ok
    end,
    Result.

stop(_State) ->
    ok.

%% internal functions

%% Same derivation loom_code_sup:init/1 already uses for the live planner, so a
%% reconstructed project gets identical worker/validation/review/merge
%% configuration to one submitted fresh in this same boot.
reconcile_projects() ->
    PlannerOptions = application:get_env(loom_code, planner, #{}),
    ProjectOptions = maps:get(project_options, PlannerOptions, #{}),
    loom_code_project_sup_sup:reconcile_from_store(ProjectOptions).
