%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Adapts a plain zero-arity function into a linked, supervisable process.
-module(loom_job).

-export([start_link/1]).

start_link(Fun) when is_function(Fun, 0) ->
    {ok, spawn_link(Fun)}.
