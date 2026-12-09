%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Declarative conditions, shared by step `run_if`, event-trigger filters, waits for
%% events in code and `cancel_on` filters. A condition reads one key path of a JSON
%% value and applies exactly one operator; it never calls host code.
%%
%% | Operator | Matches when the value at `path` |
%% | `equals`, `not_equals` | is (not) exactly the JSON value |
%% | `in`, `not_in` | is (not) one of 1..32 JSON values |
%% | `gt`, `gte`, `lt`, `lte` | compares with a number (numbers) or a string (strings, byte order: ISO 8601 times sort correctly); other types never match |
%% | `exists` | is present (`true`) or missing (`false`); JSON null is present |
%% | `contains` | is an array with that element, or a string with that substring |
%% | `starts_with` | is a string with that prefix |
%%
%% Wherever a list of conditions is accepted (all must match), an element may also
%% be a group: `#{any_of => [C, ...]}` matches when one of its 1..8 elements does,
%% `#{all_of => [C, ...]}` when all do. Groups nest up to 4 levels with at most 32
%% conditions in all, so "A and (B or (C and D))" is expressible. `run_if` takes a
%% group beside its `step` in place of a path and operator.
%%
%% A missing path matches only `not_equals`, `not_in` and `exists: false`. For
%% `run_if`, a dependency that was itself skipped has no output, so every path is
%% missing.
-module(loom_condition).
-include_lib("loom_store/include/loom_store.hrl").
-export([evaluate/3, matches/2, lookup/2, valid/1, operators/0, groups/0, leaves/1]).

-define(OPERATORS, [equals, not_equals, in, not_in, gt, gte, lt, lte, exists, contains, starts_with]).
-define(GROUPS, [any_of, all_of]).
-define(MAX_DEPTH, 4).
-define(MAX_LEAVES, 32).
-define(MAX_MEMBERS, 8).

operators() -> ?OPERATORS.
groups() -> ?GROUPS.

%% Every path-and-operator condition inside a condition or group.
leaves(#{any_of := Cs}) when is_list(Cs) -> lists:append([leaves(C) || C <- Cs]);
leaves(#{all_of := Cs}) when is_list(Cs) -> lists:append([leaves(C) || C <- Cs]);
leaves(C) -> [C].

evaluate(P, Step, Options) ->
    case maps:find(run_if, Step) of
        error -> run;
        {ok, Condition} ->
            W = loom_workflow:metadata(P),
            TaskId = maps:get(maps:get(step, Condition), maps:get(task_ids, W)),
            Output = case loom_store:get(loom_services:store(Options), tasks, TaskId) of
                {ok, T = #task{status = completed}} -> loom_workflow:output(T);
                _ -> missing
            end,
            case matches(Condition, Output) of
                true -> run;
                false -> {skip, Condition}
            end
    end.

%% `ok`, or the reason a condition is malformed: it needs exactly one operator,
%% with an operand of the operator's type; a group needs 1..8 valid members.
valid(C) ->
    case valid(C, 1) of
        {ok, Leaves} when Leaves =< ?MAX_LEAVES -> ok;
        {ok, _} -> {error, too_many_conditions};
        Error -> Error
    end.

valid(C, Depth) when is_map(C) ->
    Operators = [Op || Op <- ?OPERATORS, maps:is_key(Op, C)],
    case {[G || G <- ?GROUPS, maps:is_key(G, C)], Operators} of
        {[G], []} when not is_map_key(path, C) ->
            Members = maps:get(G, C),
            case is_list(Members) andalso length(Members) >= 1 andalso length(Members) =< ?MAX_MEMBERS of
                false -> {error, invalid_group};
                true when Depth >= ?MAX_DEPTH -> {error, group_too_deep};
                true ->
                    lists:foldl(fun
                        (M, {ok, N}) -> case valid(M, Depth + 1) of {ok, K} -> {ok, N + K}; E -> E end;
                        (_, Error) -> Error
                    end, {ok, 0}, Members)
            end;
        {[], [Op]} ->
            case operand(Op, maps:get(Op, C)) of
                true -> {ok, 1};
                false -> {error, invalid_comparison}
            end;
        _ -> {error, choose_one_comparison}
    end;
valid(_, _) -> {error, choose_one_comparison}.

operand(Op, L) when Op =:= in; Op =:= not_in -> is_list(L) andalso length(L) >= 1 andalso length(L) =< 32;
operand(Op, V) when Op =:= gt; Op =:= gte; Op =:= lt; Op =:= lte -> is_number(V) orelse is_binary(V);
operand(exists, B) -> is_boolean(B);
operand(starts_with, B) -> is_binary(B);
operand(_, _) -> true.

matches(#{any_of := Members}, Output) -> lists:any(fun(M) -> matches(M, Output) end, Members);
matches(#{all_of := Members}, Output) -> lists:all(fun(M) -> matches(M, Output) end, Members);
matches(#{path := Path} = Condition, Output) ->
    Value = lookup(Path, Output),
    [Op | _] = [K || K <- ?OPERATORS, maps:is_key(K, Condition)],
    test(Op, Value, maps:get(Op, Condition)).

test(not_equals, missing, _) -> true;
test(not_in, missing, _) -> true;
test(exists, Value, Expected) -> (Value =/= missing) =:= Expected;
test(_, missing, _) -> false;
test(equals, Value, Expected) -> Value =:= Expected;
test(not_equals, Value, Expected) -> Value =/= Expected;
test(in, Value, Values) -> lists:member(Value, Values);
test(not_in, Value, Values) -> not lists:member(Value, Values);
test(Op, Value, Bound) when Op =:= gt; Op =:= gte; Op =:= lt; Op =:= lte ->
    case comparable(Value, Bound) of
        true -> compare(Op, Value, Bound);
        false -> false
    end;
test(contains, Value, Element) when is_list(Value) -> lists:member(Element, Value);
test(contains, Value, <<>>) when is_binary(Value) -> true;
test(contains, Value, Part) when is_binary(Value), is_binary(Part) -> binary:match(Value, Part) =/= nomatch;
test(starts_with, Value, Prefix) when is_binary(Value) ->
    byte_size(Value) >= byte_size(Prefix) andalso binary:part(Value, 0, byte_size(Prefix)) =:= Prefix;
test(_, _, _) -> false.

comparable(A, B) -> (is_number(A) andalso is_number(B)) orelse (is_binary(A) andalso is_binary(B)).

compare(gt, A, B) -> A > B;
compare(gte, A, B) -> A >= B;
compare(lt, A, B) -> A < B;
compare(lte, A, B) -> A =< B.

lookup(_, missing) -> missing;
lookup([], Value) -> Value;
lookup([Key | Rest], Map) when is_map(Map) ->
    case maps:find(Key, Map) of
        {ok, Value} -> lookup(Rest, Value);
        error -> missing
    end;
lookup(_, _) -> missing.
