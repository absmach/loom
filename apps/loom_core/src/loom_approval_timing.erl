%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Compatibility entry point for the approval-wait projection.
-module(loom_approval_timing).
-export([advance/5, projection/2]).
advance(Previous, Next, Statuses, Now, Revision) ->
    loom_wait_timing:advance(Previous, Next, Statuses, Now, Revision, approval).
projection(W, Task) -> loom_wait_timing:projection(W, Task, approval).
