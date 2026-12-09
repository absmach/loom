%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_fault_tests).
-include_lib("eunit/include/eunit.hrl").

%% A fault cleared after a check read it (Loom.Testing.clear_faults racing an
%% attempt) does not fire, and the engine path asking does not crash.
cleared_fault_does_not_fire_test() ->
    loom_fault:table(),
    Key = {<<"fault-race-instance">>, 1},
    Stored = {Key, #{kind => crash, times => 1}, 0},
    true = ets:insert(loom_faults, Stored),
    ?assert(loom_fault:fire([Stored])),
    ?assertNot(loom_fault:fire([Stored])),
    true = ets:delete(loom_faults, Key),
    ?assertNot(loom_fault:fire([Stored])).
