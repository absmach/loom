%% The engine's clock. `now_ms/0` is wall-clock time in milliseconds, and
%% `send_at/3` delivers a message when that clock reaches an absolute time: every
%% sleep, wait timeout, retry backoff, flow release, step timeout and run deadline
%% is armed through it.
%%
%% Production runs on real time: `now_ms/0` is `erlang:system_time(millisecond)`
%% and `send_at/3` is `erlang:send_after/3`. A development or test VM can switch
%% the node to virtual time (`virtual/0`, used by the dev server): the clock then
%% runs at real speed plus an offset that `advance/1` moves forward, and this
%% server delivers every timer that an advance makes due at once, so a run that
%% sleeps for a day finishes in milliseconds. Virtual time is node-wide and only
%% moves forward; leases, deadlines and schedules all follow it.
-module(loom_clock).
-behaviour(gen_server).
-export([now_ms/0, send_at/3, cancel/1]).
-export([virtual/0, virtual/1, advance/1, skip/0, status/0, child_spec/0]).
-export([start_link/0, init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(KEY, {?MODULE, offset_ms}).
-define(MAX_ADVANCE_MS, 31536000000).

child_spec() -> #{id => ?MODULE, start => {?MODULE, start_link, []}, type => worker}.

%% Wall-clock (or virtual) milliseconds since the Unix epoch.
now_ms() ->
    case persistent_term:get(?KEY, undefined) of
        undefined -> erlang:system_time(millisecond);
        Offset -> erlang:system_time(millisecond) + Offset
    end.

%% Deliver `Message` to `Pid` when the clock reaches `AtMs`. Returns a reference
%% for cancel/1.
send_at(AtMs, Pid, Message) ->
    case persistent_term:get(?KEY, undefined) of
        undefined -> {real, erlang:send_after(max(0, AtMs - now_ms()), Pid, Message)};
        _ -> {virtual, gen_server:call(?MODULE, {send_at, AtMs, Pid, Message})}
    end.

cancel({real, Ref}) -> erlang:cancel_timer(Ref), ok;
cancel({virtual, Ref}) -> gen_server:cast(?MODULE, {cancel, Ref});
cancel(_) -> ok.

%% Switch this node to virtual time (idempotent). `virtual(false)` returns to
%% real time and must only be used when nothing depends on the virtual clock.
virtual() -> virtual(true).
virtual(true) ->
    case persistent_term:get(?KEY, undefined) of
        undefined -> persistent_term:put(?KEY, 0);
        _ -> ok
    end;
virtual(false) -> persistent_term:erase(?KEY), ok.

%% Move virtual time forward by `Ms` and deliver every timer now due.
advance(Ms) when is_integer(Ms), Ms >= 0, Ms =< ?MAX_ADVANCE_MS ->
    case persistent_term:get(?KEY, undefined) of
        undefined -> {error, real_clock};
        _ -> gen_server:call(?MODULE, {advance, Ms})
    end;
advance(_) -> {error, invalid_advance}.

%% Jump to the next armed timer and deliver it, if one is pending.
skip() ->
    case persistent_term:get(?KEY, undefined) of
        undefined -> {error, real_clock};
        _ -> gen_server:call(?MODULE, skip)
    end.

status() ->
    case persistent_term:get(?KEY, undefined) of
        undefined -> #{mode => real, now_unix_ms => now_ms(), offset_ms => 0, next_timer_unix_ms => null, timers => 0};
        Offset ->
            {Next, Count} = gen_server:call(?MODULE, next),
            #{mode => virtual, now_unix_ms => now_ms(), offset_ms => Offset, next_timer_unix_ms => Next, timers => Count}
    end.

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Timers: Ref => {AtMs, Pid, Message, RealTimer}. Each also has a real timer for
%% when time passes normally, so delivery never depends on an advance.
init([]) -> {ok, #{}}.

handle_call({send_at, AtMs, Pid, Message}, _, Timers) ->
    %% Timers of a process that exits are dropped, so a skip never jumps to a
    %% deadline nothing waits for any more.
    Ref = erlang:monitor(process, Pid),
    Real = erlang:send_after(max(0, AtMs - now_ms()), self(), {due, Ref}),
    {reply, Ref, Timers#{Ref => {AtMs, Pid, Message, Real}}};
handle_call({advance, Ms}, _, Timers) ->
    persistent_term:put(?KEY, persistent_term:get(?KEY, 0) + Ms),
    Next = fire_due(Timers),
    {reply, {ok, now_ms()}, rearm(Next)};
handle_call(skip, _, Timers) when map_size(Timers) =:= 0 -> {reply, {ok, none}, Timers};
handle_call(skip, _, Timers) ->
    Earliest = lists:min([At || {At, _, _, _} <- maps:values(Timers)]),
    Gap = max(0, Earliest - now_ms()),
    persistent_term:put(?KEY, persistent_term:get(?KEY, 0) + Gap),
    {reply, {ok, now_ms()}, rearm(fire_due(Timers))};
handle_call(next, _, Timers) ->
    Next = case maps:values(Timers) of
        [] -> null;
        Values -> lists:min([At || {At, _, _, _} <- Values])
    end,
    {reply, {Next, map_size(Timers)}, Timers};
handle_call(_, _, Timers) -> {reply, {error, unknown_call}, Timers}.

handle_cast({cancel, Ref}, Timers) ->
    case maps:take(Ref, Timers) of
        {{_, _, _, Real}, Rest} -> erlang:cancel_timer(Real), erlang:demonitor(Ref, [flush]), {noreply, Rest};
        error -> {noreply, Timers}
    end;
handle_cast(_, Timers) -> {noreply, Timers}.

handle_info({due, Ref}, Timers) ->
    case maps:take(Ref, Timers) of
        {{AtMs, Pid, Message, _}, Rest} ->
            %% Real time reached it; an advance may have already delivered it.
            case AtMs =< now_ms() of
                true -> erlang:demonitor(Ref, [flush]), Pid ! Message, {noreply, Rest};
                false -> {noreply, rearm(Timers)}
            end;
        error -> {noreply, Timers}
    end;
handle_info({'DOWN', Ref, process, _, _}, Timers) ->
    case maps:take(Ref, Timers) of
        {{_, _, _, Real}, Rest} -> erlang:cancel_timer(Real), {noreply, Rest};
        error -> {noreply, Timers}
    end;
handle_info(_, Timers) -> {noreply, Timers}.

fire_due(Timers) ->
    Now = now_ms(),
    maps:filter(fun(Ref, {AtMs, Pid, Message, Real}) ->
        case AtMs =< Now of
            true -> erlang:cancel_timer(Real), erlang:demonitor(Ref, [flush]), Pid ! Message, false;
            false -> true
        end
    end, Timers).

%% Real timers for what remains, against the moved clock.
rearm(Timers) ->
    maps:map(fun(Ref, {AtMs, Pid, Message, Real}) ->
        erlang:cancel_timer(Real),
        {AtMs, Pid, Message, erlang:send_after(max(0, AtMs - now_ms()), self(), {due, Ref})}
    end, Timers).
