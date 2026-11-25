%% Wake-ups for workers waiting in discovery (`discover` with `wait_ms`).
%%
%% A waiting discovery joins its instance and scope's process group; the scheduler
%% notifies that group right after it queues a remote attempt there, so the worker
%% claims it at once instead of on its next poll. The wake-up is only a hint: the
%% woken call discovers from storage again, and every waiter also rechecks
%% periodically, so a lost or missing notification (another node outside the
%% cluster, a requeue path that does not notify) costs latency, never work.
-module(loom_remote_wake).
-export([child_spec/0, notify/2, wait/3]).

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
