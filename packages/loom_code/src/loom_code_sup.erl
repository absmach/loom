%%%-------------------------------------------------------------------
%% @doc loom top level supervisor.
%% @end
%%%-------------------------------------------------------------------

-module(loom_code_sup).

-behaviour(supervisor).

-export([start_link/0]).

-export([init/1]).

-define(SERVER, ?MODULE).

start_link() ->
    supervisor:start_link({local, ?SERVER}, ?MODULE, []).

%% sup_flags() = #{strategy => strategy(),         % optional
%%                 intensity => non_neg_integer(), % optional
%%                 period => pos_integer()}        % optional
%% child_spec() = #{id => child_id(),       % mandatory
%%                  start => mfargs(),      % mandatory
%%                  restart => restart(),   % optional
%%                  shutdown => shutdown(), % optional
%%                  type => worker(),       % optional
%%                  modules => modules()}   % optional
init([]) ->
    ok = loom_code_store:init(),
    SupFlags = #{
        strategy => one_for_one,
        intensity => 5,
        period => 10
    },
    CapacityOptions = application:get_env(loom_code, capacity, #{}),
    NotificationOptions = application:get_env(loom_code, notification, #{}),
    PlannerOptions = application:get_env(loom_code, planner, #{}),
    ChildSpecs = [
        #{id => loom_context, start => {loom_context, start_link, []},
          restart => permanent, shutdown => 5000, type => worker, modules => [loom_context]},
        #{
            id => loom_code_capacity_manager,
            start => {loom_code_capacity_manager, start_link, [CapacityOptions]},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [loom_code_capacity_manager]
        },
        #{
            id => loom_code_notification_service,
            start => {loom_code_notification_service, start_link, [NotificationOptions]},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [loom_code_notification_service]
        },
        #{
            id => loom_code_project_sup_sup,
            start => {loom_code_project_sup_sup, start_link, []},
            restart => permanent,
            shutdown => infinity,
            type => supervisor,
            modules => [loom_code_project_sup_sup]
        },
        #{
            id => loom_planner,
            start => {loom_planner, start_link, [loom_planner, PlannerOptions#{project_manager => loom_code_project_sup_sup}]},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [loom_planner]
        }
    ],
    {ok, {SupFlags, ChildSpecs}}.

%% internal functions
