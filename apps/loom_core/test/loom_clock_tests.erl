%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% The engine clock across wall-clock jumps (a resume from suspend, a clock
%% step): now_ms/0 follows the OS at once, and the jump watcher delivers real
%% timers that came due during the jump and re-arms the rest.
-module(loom_clock_tests).
-include_lib("eunit/include/eunit.hrl").

-define(REAL, loom_clock_real_timers).

clock_test_() ->
    {setup,
     fun() ->
         case whereis(loom_clock) of
             undefined -> {ok, Pid} = loom_clock:start_link(), unlink(Pid), {started, Pid};
             Pid -> {running, Pid}
         end
     end,
     fun({started, Pid}) -> exit(Pid, shutdown); (_) -> ok end,
     [fun now_follows_the_os_clock/0,
      fun a_timer_due_during_a_jump_is_delivered_once/0,
      fun remaining_timers_are_rearmed_for_their_wall_time/0,
      fun cancelled_and_fired_timers_are_not_delivered_again/0,
      fun a_timer_a_year_away_is_armed_a_day_at_a_time/0,
      fun a_jump_leaves_a_fired_hop_to_the_server/0]}.

now_follows_the_os_clock() ->
    ?assert(abs(loom_clock:now_ms() - os:system_time(millisecond)) < 50).

%% As after a suspend: the wall clock passed the timer's time while its Erlang
%% timer (monotonic) still has long to go. A tick that sees the jump delivers it.
a_timer_due_during_a_jump_is_delivered_once() ->
    Key = make_ref(),
    Timer = erlang:send_after(600000, self(), late),
    true = ets:insert(?REAL, {Key, loom_clock:now_ms() - 10, self(), slept_through, Timer}),
    jump(),
    ?assertEqual(slept_through, receive slept_through = M -> M after 2000 -> missing end),
    ?assertEqual(false, erlang:read_timer(Timer)),
    ?assertEqual([], ets:lookup(?REAL, Key)),
    jump(),
    ?assertEqual(none, receive slept_through -> again after 300 -> none end).

remaining_timers_are_rearmed_for_their_wall_time() ->
    {real, Key, Old} = loom_clock:send_at(loom_clock:now_ms() + 600000, self(), later),
    %% Its wall time is now five seconds away (as if the wall clock had jumped).
    true = ets:update_element(?REAL, Key, {2, loom_clock:now_ms() + 5000}),
    jump(),
    [{Key, _, _, _, New}] = ets:lookup(?REAL, Key),
    ?assertNotEqual(Old, New),
    ?assertEqual(false, erlang:read_timer(Old)),
    Left = erlang:read_timer(New),
    ?assert(is_integer(Left) andalso Left =< 5000 andalso Left > 3000),
    ok = loom_clock:cancel({real, Key, Old}),
    ?assertEqual(false, erlang:read_timer(New)).

cancelled_and_fired_timers_are_not_delivered_again() ->
    Ref = loom_clock:send_at(loom_clock:now_ms() + 600000, self(), cancelled),
    ok = loom_clock:cancel(Ref),
    _ = loom_clock:send_at(loom_clock:now_ms() + 20, self(), fired),
    ?assertEqual(fired, receive fired = M -> M after 2000 -> missing end),
    jump(),
    ?assertEqual(none, receive cancelled -> cancelled; fired -> fired_twice after 300 -> none end).

%% An Erlang timer reaches about 49 days: a later time is reached in day-long hops,
%% the last of which delivers the message itself.
a_timer_a_year_away_is_armed_a_day_at_a_time() ->
    {real, Key, {hop, First}} = Ref = loom_clock:send_at(loom_clock:now_ms() + 365 * 86400000, self(), next_year),
    Left = erlang:read_timer(First),
    ?assert(Left > 86400000 - 5000 andalso Left =< 86400000),
    %% A hop with more than a day to go arms another hop.
    hop(Key),
    [{Key, _, _, _, {hop, Second}}] = ets:lookup(?REAL, Key),
    ?assertNotEqual(First, Second),
    %% The year has nearly passed: the next hop arms the message itself.
    true = ets:update_element(?REAL, Key, {2, loom_clock:now_ms() + 50}),
    erlang:cancel_timer(Second),
    hop(Key),
    ?assertEqual(next_year, receive next_year = M -> M after 2000 -> missing end),
    ok = loom_clock:cancel(Ref),
    %% Cancelled between hops: the hop finds nothing to arm.
    {real, Gone, {hop, Pending}} = Cancelled = loom_clock:send_at(loom_clock:now_ms() + 100 * 86400000, self(), cancelled),
    ok = loom_clock:cancel(Cancelled),
    ?assertEqual(false, erlang:read_timer(Pending)),
    hop(Gone),
    ?assertEqual([], ets:lookup(?REAL, Gone)),
    ?assertEqual(none, receive cancelled -> cancelled after 200 -> none end).

%% A hop that fired is already in the server's mailbox: a jump must not take it
%% for a delivered timer and drop the entry.
a_jump_leaves_a_fired_hop_to_the_server() ->
    Key = make_ref(),
    Fired = erlang:send_after(0, self(), ignored),
    receive ignored -> ok end,
    true = ets:insert(?REAL, {Key, loom_clock:now_ms() + 30 * 86400000, self(), later, {hop, Fired}}),
    jump(),
    ?assertMatch([{Key, _, _, _, {hop, Fired}}], ets:lookup(?REAL, Key)),
    ok = loom_clock:cancel({real, Key, {hop, Fired}}).

%% A hop's timer fired: the server arms the next.
hop(Key) ->
    whereis(loom_clock) ! {hop, Key},
    _ = sys:get_state(loom_clock),
    ok.

%% The tick a real wall-clock jump produces: the previous skew far from the current one.
jump() ->
    Skew = os:system_time(millisecond) - erlang:monotonic_time(millisecond),
    whereis(loom_clock) ! {tick, Skew - 3600000},
    %% The server handles messages in order: this returns after the tick.
    _ = sys:get_state(loom_clock),
    ok.
