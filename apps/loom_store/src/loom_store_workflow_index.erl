%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Derived creation keys only. This storage helper never interprets lifecycle
%% state or grants authority; native queries authorize every returned workflow.
-module(loom_store_workflow_index).
-include("loom_store.hrl").
-export([key/1]).

key(#project{id = Id, planning_context = #{workflow := #{
        context := #{scope := Scope}, created_at := Created}}})
        when is_map(Scope), is_integer(Created), Created >= 0, is_binary(Id) ->
    {Scope, Created, Id};
key(_) -> undefined.
