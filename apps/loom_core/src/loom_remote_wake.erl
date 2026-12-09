%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Wake-ups for workers waiting in discovery (`discover` with `wait_ms`).
%%
%% A waiting discovery joins its instance and scope's process group; the scheduler
%% notifies that group right after it queues a remote attempt there, so the worker
%% claims it at once instead of on its next poll. The wake-up is only a hint: the
%% woken call discovers from storage again, and every waiter also rechecks
%% periodically, so a lost or missing notification (another node outside the
%% cluster, a requeue path that does not notify) costs latency, never work.
-module(loom_remote_wake).
-export([child_spec/0, notify/2, wait/3, watch/3, changed/1, pause/1, follow/1, runs_changed/1]).

-define(GROUP, ?MODULE).
-define(RECHECK_MS, 1000).
-define(MAX_WAIT_MS, 25000).

child_spec() ->
    #{id => ?GROUP, start => {pg, start_link, [?GROUP]}, type => worker}.

%% Notify every discovery waiting on this instance and scope.
notify(InstanceId, Scope) ->
    case whereis(?GROUP) of
        undefined -> ok;
        _ -> lists:foreach(fun(Pid) -> Pid ! {?MODULE, ready} end, pg:get_members(?GROUP, {InstanceId, Scope}))
    end.

%% Run `Discover` until it finds attempts or `WaitMs` passes, woken by attempts
%% queued in any of `Scopes`. `Found(Reply)` says whether a reply ends the wait.
%% Without the group, it degrades to a plain poll.
wait(Discover, Found, {InstanceId, Scopes, WaitMs}) when is_list(Scopes) ->
    Until = erlang:monotonic_time(millisecond) + min(WaitMs, ?MAX_WAIT_MS),
    Groups = [{InstanceId, Scope} || Scope <- Scopes],
    Joined = whereis(?GROUP) =/= undefined,
    case Joined of true -> [ok = pg:join(?GROUP, G, self()) || G <- Groups]; false -> ok end,
    try loop(Discover, Found, Until)
    after
        case Joined of true -> [pg:leave(?GROUP, G, self()) || G <- Groups]; false -> ok end,
        flush()
    end.

loop(Discover, Found, Until) ->
    Reply = Discover(),
    Left = Until - erlang:monotonic_time(millisecond),
    case Found(Reply) orelse Left =< 0 of
        true -> Reply;
        false ->
            receive {?MODULE, ready} -> flush(), loop(Discover, Found, Until)
            after min(Left, ?RECHECK_MS) -> loop(Discover, Found, Until)
            end
    end.

flush() ->
    receive {?MODULE, ready} -> flush() after 0 -> ok end.

%% The process waiting on one remote attempt (loom_remote:await/2) runs `Fun`
%% in that attempt's group, so a worker's report wakes it (pause/1) instead of
%% its next poll finding it, and in its run's, so the run's end does. Polls remain
%% the fallback, as for discovery.
watch(AttemptId, RunId, Fun) ->
    Groups = case whereis(?GROUP) of undefined -> []; _ -> [{attempt, AttemptId}, {run, RunId}] end,
    [ok = pg:join(?GROUP, G, self()) || G <- Groups],
    try Fun()
    after
        [pg:leave(?GROUP, G, self()) || G <- Groups],
        flush_changed()
    end.

%% A worker request on the attempt committed: wake whoever waits on it.
changed(AttemptId) ->
    case whereis(?GROUP) of
        undefined -> ok;
        _ -> lists:foreach(fun(Pid) -> Pid ! {?MODULE, changed} end, pg:get_members(?GROUP, {attempt, AttemptId}))
    end.

%% Wait up to `Ms` for a change: `woken` or `timeout`.
pause(Ms) ->
    receive {?MODULE, Change} when Change =:= changed; Change =:= run_changed -> flush_changed(), woken
    after Ms -> timeout
    end.

flush_changed() ->
    receive {?MODULE, Change} when Change =:= changed; Change =:= run_changed -> flush_changed() after 0 -> ok end.

%% A run's coordinator follows its own run: a change of that run, or of a run
%% it waits on (a child, a map item, a service call), wakes its child poll
%% ({loom_remote_wake, run_changed}). The poll remains the fallback.
follow(RunId) ->
    case whereis(?GROUP) of
        undefined -> ok;
        _ -> ok = pg:join(?GROUP, {run, RunId}, self())
    end.

runs_changed(RunIds) ->
    case whereis(?GROUP) of
        undefined -> ok;
        _ -> [Pid ! {?MODULE, run_changed} || Id <- RunIds, Pid <- pg:get_members(?GROUP, {run, Id})], ok
    end.
