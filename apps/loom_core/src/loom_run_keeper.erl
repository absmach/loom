%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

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
%%
%% It also ends the processes of runs that have ended, or are suspended, for a whole
%% interval: a server that runs for months would otherwise keep those of every run it
%% ever had. Such a run needs none, as after a restart: reading it uses the store, and
%% resuming or retrying it, by this same owner, starts new ones.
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
            try stop_idle(sweep(Registry, Options, Now))
            after
                %% A large instance is checked less often: at most 2% of the time.
                Done = case erlang:erase({?MODULE, done}) of undefined -> erlang:monotonic_time(millisecond); At -> At end,
                erlang:put({?MODULE, next}, Done + max(?EVERY_MS, 50 * (Done - Now)))
            end
    end.

sweep(Registry, Options, Now) ->
    Store = loom_services:store(Options),
    Manager = loom_services:resolve({loom_service, Registry, loom_project_sup_sup}),
    %% Stored runs first: one stored in between has no process yet and is not seen.
    Stored = loom_store:active_run_ids(Store),
    Driven = maps:from_list(loom_project_sup_sup:projects(Manager)),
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
    erlang:put({?MODULE, done}, erlang:monotonic_time(millisecond)),
    {Manager, maps:without(Stored, Driven)}.

%% A run with the same process and not active at two checks in a row ended or is
%% suspended. One that began since the stored runs were read is active at the next.
stop_idle({Manager, Idle}) ->
    Before = case erlang:get({?MODULE, idle}) of undefined -> #{}; B -> B end,
    Ended = [Id || {Id, Sup} <- maps:to_list(Idle), maps:get(Id, Before, none) =:= Sup, quiet(Sup)],
    [loom_project_sup_sup:stop_project(Manager, Id) || Id <- Ended],
    erlang:put({?MODULE, idle}, maps:without(Ended, Idle)),
    ok.
%% No attempt is watched any more (one that reports its cancellation late can be).
quiet(Sup) ->
    try lists:keyfind(loom_scheduler, 1, supervisor:which_children(Sup)) of
        {_, Scheduler, _, _} when is_pid(Scheduler) ->
            #{pending := Pending, workers := Workers} = loom_scheduler:status(Scheduler),
            map_size(Pending) + map_size(Workers) =:= 0;
        _ -> false
    catch exit:_ -> false
    end.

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
