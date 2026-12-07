%% Every active run has a process driving it (loom_project_sup).
%%
%% A run is stored before its process runs, and by different owners: a lost reply
%% to the commit, a store error right after it or the death of the caller that
%% released the run leaves an active run nobody drives, which a repeated submission
%% still answers as accepted. A process that keeps crashing ends as well: it is not
%% restarted by its supervisor (loom_project_sup_sup), where one broken run would
%% use up the restarts of all.
%%
%% The instance's recovery owner calls check/2 at each tick. It compares the IDs of
%% the stored active runs with the processes there are and starts the missing ones
%% as after a restart (nothing is repeated blindly). Runs are resumed and released
%% by that same owner, so no check sees one half done; a start under way elsewhere
%% is serialized by the supervisor, which keeps the first. A run that ends up here
%% again waits longer each time. State is the recovery owner's process dictionary.
-module(loom_run_keeper).
-include_lib("loom_store/include/loom_store.hrl").
-export([check/2]).

-define(EVERY_MS, 5000).
-define(MAX_WAIT_MS, 600000).

check(Registry, Options) ->
    Now = erlang:monotonic_time(millisecond),
    case erlang:get({?MODULE, next}) of
        Next when is_integer(Next), Now < Next -> ok;
        _ ->
            try sweep(Registry, Options, Now)
            after
                %% A large instance is checked less often: at most 2% of the time.
                Done = erlang:monotonic_time(millisecond),
                erlang:put({?MODULE, next}, Done + max(?EVERY_MS, 50 * (Done - Now)))
            end
    end.

sweep(Registry, Options, Now) ->
    Store = loom_services:store(Options),
    Manager = loom_services:resolve({loom_service, Registry, loom_project_sup_sup}),
    %% Stored runs first: one stored in between has no process yet and is not seen.
    Stored = loom_store:active_run_ids(Store),
    Driven = maps:from_list([{Id, true} || {Id, _} <- loom_project_sup_sup:projects(Manager)]),
    Known = case erlang:get({?MODULE, known}) of undefined -> #{}; K -> K end,
    %% Forget a run that has been well for longer than it would have waited.
    Kept = maps:filter(fun(Id, {_, At, Wait}) ->
        not is_map_key(Id, Driven) orelse Now < At + 2 * Wait end, Known),
    Next = lists:foldl(fun(Id, Acc) ->
        case {is_map_key(Id, Driven), Acc} of
            {true, _} -> Acc;
            {_, #{Id := {_, At, _}}} when Now < At -> Acc;
            _ -> restart(Manager, Options, Store, Id, Now, Acc)
        end
    end, maps:with(Stored, Kept), Stored),
    erlang:put({?MODULE, known}, Next),
    ok.

restart(Manager, Options, Store, Id, Now, Known) ->
    case loom_store:get(Store, projects, Id) of
        {ok, P} ->
            case loom_project_coordinator:needs_restart_reconciliation(P) of
                true ->
                    {Times, _, _} = maps:get(Id, Known, {0, 0, 0}),
                    Wait = min(?MAX_WAIT_MS, ?EVERY_MS bsl min(Times, 10)),
                    logger:warning("loom: active run ~ts had no process (~b before); starting one", [Id, Times]),
                    loom_project_sup_sup:reconcile_project(Manager, P, Options, Times =:= 0),
                    Known#{Id => {Times + 1, Now + Wait, Wait}};
                false -> Known
            end;
        _ -> Known
    end.
