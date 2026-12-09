%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Which alert channels already received a notification, so a delivery retried
%% because another channel failed does not post twice. Node-local and in memory:
%% after a node restart a retry may repeat a channel (delivery stays at least
%% once). Entries expire after a day.
-module(loom_alert_ledger).
-behaviour(gen_server).
-export([start_link/0, child_spec/0, delivered/1, record/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(TABLE, ?MODULE).
-define(TTL_MS, 86400000).
-define(PRUNE_MS, 60000).

child_spec() -> #{id => ?MODULE, start => {?MODULE, start_link, []}, type => worker}.
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

delivered(Key) ->
    try ets:member(?TABLE, Key) catch error:badarg -> false end.

record(Key) ->
    try ets:insert(?TABLE, {Key, erlang:monotonic_time(millisecond)}), ok catch error:badarg -> ok end.

init([]) ->
    ets:new(?TABLE, [named_table, public, set, {write_concurrency, true}]),
    erlang:send_after(?PRUNE_MS, self(), prune),
    {ok, #{}}.

handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(_, S) -> {noreply, S}.
handle_info(prune, S) ->
    Old = erlang:monotonic_time(millisecond) - ?TTL_MS,
    ets:select_delete(?TABLE, [{{'_', '$1'}, [{'<', '$1', Old}], [true]}]),
    erlang:send_after(?PRUNE_MS, self(), prune),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.
