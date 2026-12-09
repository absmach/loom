%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Derived ownership keys only; lifecycle/reservation rules belong to core.
-module(loom_store_execution_index).
-include("loom_store.hrl").
-export([key/1]).

key(#execution{id = Id, project_id = Project}) when is_binary(Id), is_binary(Project) -> {Project, Id};
key(_) -> undefined.
