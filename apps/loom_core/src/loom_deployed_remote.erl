%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Stands in for the code of a deployed operation that remote workers run.
-module(loom_deployed_remote).
-export([execute/2]).
execute(_, _) -> error(remote_operation_executed_locally).
