%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_graph).
-export([validate_dependencies/1]).
validate_dependencies(Steps) when is_list(Steps), Steps =/= [] ->
    try
        true = lists:all(fun(#{id := Id, dependencies := Ds}) ->
            is_binary(Id) andalso byte_size(Id) > 0 andalso is_list(Ds) andalso
            lists:all(fun is_binary/1, Ds); (_) -> false end, Steps),
        Ids = [maps:get(id, S) || S <- Steps],
        true = length(Ids) =:= length(lists:usort(Ids)),
        true = lists:all(fun(S) -> lists:all(fun(D) -> lists:member(D, Ids) end,
            maps:get(dependencies, S)) end, Steps),
        true = acyclic(Steps, []),
        {ok, Steps}
    catch _:_ -> {error, {invalid_graph, [invalid_dependencies]}} end;
validate_dependencies(_) -> {error, {invalid_graph, [tasks_must_be_nonempty_list]}}.
acyclic([], _) -> true;
acyclic(Steps, Done) ->
    {Ready, Rest} = lists:partition(fun(S) -> lists:all(fun(D) -> lists:member(D, Done) end,
        maps:get(dependencies, S)) end, Steps),
    Ready =/= [] andalso acyclic(Rest, Done ++ [maps:get(id, S) || S <- Ready]).
