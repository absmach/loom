%%%-------------------------------------------------------------------
%% @doc loom top level supervisor.
%% @end
%%%-------------------------------------------------------------------

-module(loom_sup).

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
    SupFlags = #{
        strategy => one_for_one,
        intensity => 5,
        period => 10
    },
    CapacityOptions = application:get_env(loom, capacity, #{}),
    NotificationOptions = application:get_env(loom, notification, #{}),
    AdmissionOptions = application:get_env(loom, admission, #{}),
    ChildSpecs = [
        #{
            id => loom_capacity_manager,
            start => {loom_capacity_manager, start_link, [CapacityOptions]},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [loom_capacity_manager]
        },
        #{
            id => loom_notification_service,
            start => {loom_notification_service, start_link, [NotificationOptions]},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [loom_notification_service]
        },
        #{
            id => loom_project_sup_sup,
            start => {loom_project_sup_sup, start_link, []},
            restart => permanent,
            shutdown => infinity,
            type => supervisor,
            modules => [loom_project_sup_sup]
        },
        #{
            id => loom_plan_admission,
            start => {loom_plan_admission, start_link, [loom_plan_admission, AdmissionOptions#{project_manager => loom_project_sup_sup}]},
            restart => permanent,
            shutdown => 5000,
            type => worker,
            modules => [loom_plan_admission]
        }
    ],
    HttpSpecs = case application:get_env(loom, http, #{enabled => false}) of
        #{enabled := true} = HttpOptions -> [#{id => loom_http,
            start => {loom_http, start_link, [HttpOptions]}, restart => permanent,
            shutdown => 5000, type => worker, modules => [loom_http]}];
        _ -> []
    end,
    {ok, {SupFlags, ChildSpecs ++ HttpSpecs}}.

%% internal functions
