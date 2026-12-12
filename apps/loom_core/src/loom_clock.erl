%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% The engine's clock. `now_ms/0` is wall-clock time in milliseconds, and
%% `send_at/3` delivers a message when that clock reaches an absolute time: every
%% sleep, wait timeout, retry backoff, flow release, step timeout and run deadline
%% is armed through it.
%%
%% Production runs on real time: `now_ms/0` is the operating system's wall clock
%% (`os:system_time/1`) and `send_at/3` arms an `erlang:send_after/3` timer.
%% Erlang's own system time is not used: it is derived from the monotonic clock,
%% which stops while the machine is suspended (or a VM is paused), and it catches
%% up with the OS clock only about a minute after the machine wakes; in between,
%% every deadline, lease and timestamp Loom computed would be short by the whole
%% sleep. For the same reason a real timer counts monotonic time, so the clock
%% server watches for wall-clock jumps: after one, it delivers every timer that
%% is now due and re-arms the rest for their remaining wall time. An Erlang timer
%% reaches about 49 days at most, so a timer due later than a day away is armed
%% for a day at a time: each hop goes to the clock server, which arms the next. A development or test VM can switch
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
%% Real timers: {Key, AtMs, Pid, Message, ErlangTimer}, for the jump watcher.
-define(REAL, loom_clock_real_timers).
-define(TICK_MS, 1000).
%% A wall-clock move against the monotonic clock beyond this is a jump.
-define(JUMP_MS, 500).
%% The longest single Erlang timer armed; a later time is reached in hops.
-define(HOP_MS, 86400000).
-define(MAX_ADVANCE_MS, 31536000000).

child_spec() -> #{id => ?MODULE, start => {?MODULE, start_link, []}, type => worker}.

%% Wall-clock (or virtual) milliseconds since the Unix epoch.
now_ms() ->
    case persistent_term:get(?KEY, undefined) of
        undefined -> os:system_time(millisecond);
        Offset -> os:system_time(millisecond) + Offset
    end.

%% Deliver `Message` to `Pid` when the clock reaches `AtMs`. Returns a reference
%% for cancel/1.
send_at(AtMs, Pid, Message) ->
    case persistent_term:get(?KEY, undefined) of
        undefined ->
            Key = make_ref(),
            Timer = arm(Key, AtMs, Pid, Message),
            %% Recorded for the jump watcher; without the table (the clock server
            %% restarting) the timer still fires, only off by a jump.
            try ets:insert(?REAL, {Key, AtMs, Pid, Message, Timer}) catch error:badarg -> ok end,
            {real, Key, Timer};
        _ -> {virtual, gen_server:call(?MODULE, {send_at, AtMs, Pid, Message})}
    end.

cancel({real, Key, Timer}) ->
    case try ets:take(?REAL, Key) catch error:badarg -> [] end of
        [{_, _, _, _, Current}] -> erlang:cancel_timer(timer(Current));
        [] -> erlang:cancel_timer(timer(Timer))
    end,
    ok;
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
%% when time passes normally, so delivery never depends on an advance. The
%% server also owns the real-timer table and checks the wall clock every second.
init([]) ->
    ets:new(?REAL, [named_table, public, set, {write_concurrency, true}, {read_concurrency, true}]),
    erlang:send_after(?TICK_MS, self(), {tick, skew()}),
    {ok, #{}}.

handle_call({send_at, AtMs, Pid, Message}, _, Timers) ->
    %% Timers of a process that exits are dropped, so a skip never jumps to a
    %% deadline nothing waits for any more.
    Ref = erlang:monitor(process, Pid),
    Real = erlang:send_after(hop(AtMs), self(), {due, Ref}),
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
handle_info({tick, Before}, Timers) ->
    Skew = skew(),
    case abs(Skew - Before) > ?JUMP_MS of
        true -> jumped();
        false -> ok
    end,
    sweep(),
    erlang:send_after(?TICK_MS, self(), {tick, Skew}),
    {noreply, Timers};
%% A real timer's hop: arm the next, unless it was cancelled (or a jump re-armed it).
handle_info({hop, Key}, Timers) ->
    case ets:lookup(?REAL, Key) of
        [{_, AtMs, Pid, Message, {hop, _}}] -> rearmed(Key, arm(Key, AtMs, Pid, Message));
        _ -> ok
    end,
    {noreply, Timers};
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
        {AtMs, Pid, Message, erlang:send_after(hop(AtMs), self(), {due, Ref})}
    end, Timers).

%% How far the wall clock is ahead of the monotonic clock: it grows when the
%% wall clock jumps forward (a resume from suspend, a clock step) and shrinks
%% when it is stepped back.
skew() -> os:system_time(millisecond) - erlang:monotonic_time(millisecond).

%% After a jump either way: deliver the real timers now due and re-arm the
%% others for their remaining wall time (after a step back they would otherwise
%% fire early). A timer `erlang:cancel_timer/1` finds already fired was
%% delivered, so nothing is delivered twice.
jumped() ->
    Now = now_ms(),
    lists:foreach(fun({Key, AtMs, Pid, Message, Timer}) ->
        case erlang:cancel_timer(timer(Timer)) of
            %% A hop that fired is in this server's mailbox and arms the next itself.
            false when element(1, Timer) =:= hop -> ok;
            false -> ets:delete(?REAL, Key);
            _ when AtMs =< Now -> ets:delete(?REAL, Key), Pid ! Message;
            _ -> rearmed(Key, arm(Key, AtMs, Pid, Message))
        end
    end, ets:tab2list(?REAL)).

%% A real timer for `AtMs`: the message itself if it is due within a hop, else a
%% hop to this server.
arm(Key, AtMs, Pid, Message) ->
    case AtMs - now_ms() > ?HOP_MS of
        true -> {hop, erlang:send_after(?HOP_MS, ?MODULE, {hop, Key})};
        false -> erlang:send_after(hop(AtMs), Pid, Message)
    end.

%% Record a re-armed timer; cancel/1 may have taken the entry meanwhile: then the
%% new timer goes too.
rearmed(Key, Timer) ->
    case ets:update_element(?REAL, Key, {5, Timer}) of
        true -> ok;
        false -> erlang:cancel_timer(timer(Timer))
    end.

timer({hop, Timer}) -> Timer;
timer(Timer) -> Timer.

%% Milliseconds to arm for `AtMs`: what remains, at most one hop.
hop(AtMs) -> min(?HOP_MS, max(0, AtMs - now_ms())).


%% Entries of timers that fired normally, well past their time.
sweep() ->
    Old = now_ms() - 60000,
    ets:select_delete(?REAL, [{{'_', '$1', '_', '_', '_'}, [{'<', '$1', Old}], [true]}]).

