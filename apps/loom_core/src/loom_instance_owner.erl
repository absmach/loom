%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% A significant child converts loss of the dedicated SQL owner into orderly
%% shutdown of the entire instance. It never opens a replacement owner session.
-module(loom_instance_owner).
-behaviour(gen_server).
-export([start_link/1, init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link(Store) -> gen_server:start_link(?MODULE, Store, []).
init({loom_store_pg, #{owner := Owner}}) ->
    {ok, monitor(process, Owner)}.
handle_call(_, _, State) -> {reply, {error, unsupported}, State}.
handle_cast(_, State) -> {noreply, State}.
handle_info({'DOWN', Ref, process, _, _}, Ref) -> {stop, normal, Ref};
handle_info(_, State) -> {noreply, State}.
