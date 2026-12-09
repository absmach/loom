%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Raw status/time keys. Core chooses which statuses are terminal and grants
%% authority. Unknown timestamps remain addressable instead of disappearing.
-module(loom_store_finish_index).
-include("loom_store.hrl").
-export([key/1, keys/6]).

key(#project{id = Id, status = Status, planning_context = #{workflow := W = #{context := #{scope := Scope}}}})
        when is_binary(Id), is_atom(Status), is_map(Scope) ->
    Time = case maps:get(finished_at, W, undefined) of
        N when is_integer(N), N >= 0, N =< 9007199254740991 -> N;
        _ -> unknown
    end,
    {Scope, Status, Time, Id};
key(_) -> undefined.

keys(Next, Scope, Statuses, From, Before, Limit) ->
    groups(Next, Scope, Statuses, From, Before, Limit, []).
groups(_, _, [], _, _, _, Acc) -> {ok, lists:reverse(Acc)};
groups(Next, Scope, [Status | Rest], From, Before, Limit, Acc) ->
    range(Next, Scope, Status, Rest, From, Before, {Scope, Status, From, 0}, Limit, Acc).
range(Next, Scope, Status, Rest, From, Before, Key, Limit, Acc) ->
    case Next(Key) of
        {Scope, Status, Time, _} = K when is_integer(Time), Time >= From, Time < Before ->
            case Limit of
                0 -> {error, query_limit_exceeded};
                _ -> range(Next, Scope, Status, Rest, From, Before, K, Limit - 1, [K | Acc])
            end;
        _ -> unknown(Next, Scope, Status, Rest, From, Before, {Scope, Status, unknown, 0}, Limit, Acc)
    end.
unknown(Next, Scope, Status, Rest, From, Before, Key, Limit, Acc) ->
    case Next(Key) of
        {Scope, Status, unknown, _} = K ->
            case Limit of
                0 -> {error, query_limit_exceeded};
                _ -> unknown(Next, Scope, Status, Rest, From, Before, K, Limit - 1, [K | Acc])
            end;
        _ -> groups(Next, Scope, Rest, From, Before, Limit, Acc)
    end.
