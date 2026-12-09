%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% A definition's optional `input_schema`: a strict subset of JSON Schema that
%% every submission's input must satisfy, and that tool interfaces (MCP) publish
%% so agents know what to send.
%%
%% Keywords: type (one or a list of object, array, string, number, integer,
%% boolean, null), properties, required, additionalProperties (boolean or a
%% schema), items, enum, const, minimum, maximum, exclusiveMinimum,
%% exclusiveMaximum, minLength, maxLength, minItems, maxItems, anyOf, allOf,
%% oneOf, and the annotations title, description, default, examples and format.
%% Any other keyword (such as $ref or pattern) makes the schema invalid, so an
%% author learns it would not be enforced. Nesting is at most 16 levels.
-module(loom_input_schema).
-export([valid/1, check/2, describe/1]).

-define(DEPTH, 16).
-define(TYPES, [<<"object">>, <<"array">>, <<"string">>, <<"number">>, <<"integer">>, <<"boolean">>, <<"null">>]).
-define(ANNOTATIONS, [<<"title">>, <<"description">>, <<"default">>, <<"examples">>, <<"format">>, <<"$schema">>]).

%% ok | {error, Path, Reason}: is this a schema Loom can enforce?
valid(Schema) -> try schema(Schema, [], 0) catch throw:{invalid, P, R} -> {error, P, R} end.

schema(_, Path, D) when D > ?DEPTH -> throw({invalid, Path, schema_too_deep});
schema(true, _, _) -> ok;
schema(false, _, _) -> ok;
schema(S, Path, D) when is_map(S) ->
    maps:foreach(fun(K, V) -> keyword(K, V, Path ++ [K], D) end, S);
schema(_, Path, _) -> throw({invalid, Path, schema_object_required}).

keyword(<<"type">>, T, P, _) when is_binary(T) -> require(lists:member(T, ?TYPES), P, unknown_type);
keyword(<<"type">>, Ts, P, _) when is_list(Ts), Ts =/= [] ->
    require(lists:all(fun(T) -> lists:member(T, ?TYPES) end, Ts), P, unknown_type);
keyword(<<"properties">>, Props, P, D) when is_map(Props) ->
    maps:foreach(fun(K, V) -> schema(V, P ++ [K], D + 1) end, Props);
keyword(<<"required">>, R, P, _) when is_list(R) -> require(lists:all(fun is_binary/1, R), P, invalid_required);
keyword(<<"additionalProperties">>, A, P, D) -> schema(A, P, D + 1);
keyword(<<"items">>, I, P, D) -> schema(I, P, D + 1);
keyword(<<"enum">>, E, _, _) when is_list(E), E =/= [] -> ok;
keyword(<<"const">>, _, _, _) -> ok;
keyword(K, V, P, _) when K =:= <<"minimum">>; K =:= <<"maximum">>; K =:= <<"exclusiveMinimum">>;
                         K =:= <<"exclusiveMaximum">> -> require(is_number(V), P, number_required);
keyword(K, V, P, _) when K =:= <<"minLength">>; K =:= <<"maxLength">>; K =:= <<"minItems">>; K =:= <<"maxItems">> ->
    require(is_integer(V) andalso V >= 0, P, nonnegative_integer_required);
keyword(K, Ss, P, D) when (K =:= <<"anyOf">> orelse K =:= <<"allOf">> orelse K =:= <<"oneOf">>), is_list(Ss), Ss =/= [] ->
    lists:foreach(fun({N, S}) -> schema(S, P ++ [N - 1], D + 1) end, lists:enumerate(Ss));
keyword(K, _, P, _) ->
    require(lists:member(K, ?ANNOTATIONS), P, unsupported_keyword).

%% A mismatch reason as text, for JSON outputs: `type: "string"`.
describe(Reason) when is_atom(Reason) -> atom_to_binary(Reason);
describe({Name, Detail}) when is_atom(Name) ->
    <<(atom_to_binary(Name))/binary, ": ", (iolist_to_binary(json:encode(Detail)))/binary>>;
describe(Reason) -> iolist_to_binary(io_lib:format("~0p", [Reason])).

%% ok | {error, Path, Reason}: does the value satisfy the schema?
check(Schema, Value) -> try value(Schema, Value, []) catch throw:{invalid, P, R} -> {error, P, R} end.

value(true, _, _) -> ok;
value(false, _, P) -> throw({invalid, P, not_allowed});
value(S, V, P) ->
    maps:foreach(fun(K, Rule) -> rule(K, Rule, V, P, S) end, S).

rule(<<"type">>, T, V, P, _) when is_binary(T) -> require(type(T, V), P, {type, T});
rule(<<"type">>, Ts, V, P, _) -> require(lists:any(fun(T) -> type(T, V) end, Ts), P, {type, Ts});
rule(<<"properties">>, Props, V, P, _) when is_map(V) ->
    maps:foreach(fun(K, Sub) ->
        case maps:find(K, V) of {ok, Item} -> value(Sub, Item, P ++ [K]); error -> ok end
    end, Props);
rule(<<"required">>, R, V, P, _) when is_map(V) ->
    [throw({invalid, P ++ [K], required}) || K <- R, not maps:is_key(K, V)], ok;
rule(<<"additionalProperties">>, A, V, P, S) when is_map(V) ->
    Known = maps:get(<<"properties">>, S, #{}),
    maps:foreach(fun(K, Item) ->
        case maps:is_key(K, Known) of
            true -> ok;
            false when A =:= false -> throw({invalid, P ++ [K], unknown_property});
            false -> value(A, Item, P ++ [K])
        end
    end, V);
rule(<<"items">>, I, V, P, _) when is_list(V) ->
    lists:foreach(fun({N, Item}) -> value(I, Item, P ++ [N - 1]) end, lists:enumerate(V));
rule(<<"enum">>, E, V, P, _) -> require(lists:any(fun(X) -> equal(X, V) end, E), P, not_in_enum);
rule(<<"const">>, C, V, P, _) -> require(equal(C, V), P, not_const);
rule(<<"minimum">>, M, V, P, _) when is_number(V) -> require(V >= M, P, below_minimum);
rule(<<"maximum">>, M, V, P, _) when is_number(V) -> require(V =< M, P, above_maximum);
rule(<<"exclusiveMinimum">>, M, V, P, _) when is_number(V) -> require(V > M, P, below_minimum);
rule(<<"exclusiveMaximum">>, M, V, P, _) when is_number(V) -> require(V < M, P, above_maximum);
rule(<<"minLength">>, M, V, P, _) when is_binary(V) -> require(chars(V) >= M, P, too_short);
rule(<<"maxLength">>, M, V, P, _) when is_binary(V) -> require(chars(V) =< M, P, too_long);
rule(<<"minItems">>, M, V, P, _) when is_list(V) -> require(length(V) >= M, P, too_few_items);
rule(<<"maxItems">>, M, V, P, _) when is_list(V) -> require(length(V) =< M, P, too_many_items);
rule(<<"allOf">>, Ss, V, P, _) -> lists:foreach(fun(S) -> value(S, V, P) end, Ss);
rule(<<"anyOf">>, Ss, V, P, _) -> require(lists:any(fun(S) -> check(S, V) =:= ok end, Ss), P, no_match);
rule(<<"oneOf">>, Ss, V, P, _) -> require(length([S || S <- Ss, check(S, V) =:= ok]) =:= 1, P, not_exactly_one);
%% Annotations, and keywords that do not apply to this value's type.
rule(_, _, _, _, _) -> ok.

type(<<"object">>, V) -> is_map(V);
type(<<"array">>, V) -> is_list(V);
type(<<"string">>, V) -> is_binary(V);
type(<<"number">>, V) -> is_number(V);
type(<<"integer">>, V) -> is_integer(V) orelse (is_float(V) andalso V == trunc(V));
type(<<"boolean">>, V) -> is_boolean(V);
type(<<"null">>, V) -> V =:= null.

%% JSON equality: 1 and 1.0 are equal.
equal(A, B) when is_number(A), is_number(B) -> A == B;
equal(A, B) when is_map(A), is_map(B) ->
    map_size(A) =:= map_size(B) andalso lists:all(fun({K, V}) ->
        case maps:find(K, B) of {ok, W} -> equal(V, W); error -> false end end, maps:to_list(A));
equal(A, B) when is_list(A), is_list(B) ->
    length(A) =:= length(B) andalso lists:all(fun({X, Y}) -> equal(X, Y) end, lists:zip(A, B));
equal(A, B) -> A =:= B.

chars(B) -> case unicode:characters_to_list(B) of L when is_list(L) -> length(L); _ -> byte_size(B) end.

require(true, _, _) -> ok;
require(false, Path, Reason) -> throw({invalid, Path, Reason}).
