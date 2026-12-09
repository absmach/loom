%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Versioned, bounded lossless native-term envelope. No ETF/executable terms.
%% Binary keys differ from atom keys; arbitrary binary/NUL data is base64 encoded.
-module(loom_pg_codec).
-export([encode/1, decode/1]).
-define(MAX,4194304).
%% Public JSON depth 24 grows when map pairs, records and retained engine
%% metadata wrap it. A full 64-entry activity window can exceed 100,000 nodes.
%% Keep a fixed private envelope; the public budgets and byte limit stay intact.
-define(MAX_DEPTH,64).
-define(MAX_NODES,200000).

encode(Value) ->
    try
        %% Bound aggregate input before allocating base64/tagged representations.
        _ = size_bound(Value,0,?MAX_NODES,?MAX),
        {Tagged,_} = enc(Value,0,?MAX_NODES),
        B = iolist_to_binary(json:encode([<<"loom-term-v1">>,Tagged])),
        true = byte_size(B) =< ?MAX, {ok,B}
    catch _:_ -> {error,invalid_store_value} end.

decode(B) when is_binary(B), byte_size(B) =< ?MAX ->
    try
        %% Bound parser nesting before allocating its result.
        ok = nesting(B),
        [<<"loom-term-v1">>,Tagged] = json:decode(B),
        {Value,_} = dec(Tagged,0,?MAX_NODES),
        %% Reject duplicate keys, alternative encodings and noncanonical payloads.
        {ok,B} = encode(Value), {ok,Value}
    catch _:_ -> {error,invalid_store_encoding} end;
decode(_) -> {error,invalid_store_encoding}.

enc(_,D,N) when D > ?MAX_DEPTH; N < 1 -> error(limit);
enc(V,_,N) when is_binary(V), byte_size(V) =< ?MAX -> {[<<"b">>,base64:encode(V)],N-1};
enc(V,_,N) when is_atom(V) -> {[<<"a">>,atom_to_binary(V,utf8)],N-1};
enc(V,_,N) when is_integer(V), V >= -9007199254740991, V =< 9007199254740991 -> {[<<"i">>,V],N-1};
enc(V,_,N) when is_float(V) -> {[<<"f">>,float_to_binary(V,[short])],N-1};
enc(V,D,N) when is_tuple(V) -> {L,R} = enc_list(tuple_to_list(V),D+1,N-1), {[<<"t">>,L],R};
enc(V,D,N) when is_list(V) -> {L,R} = enc_list(V,D+1,N-1), {[<<"l">>,L],R};
enc(V,D,N) when is_map(V) ->
    {L,R} = enc_list(lists:sort(maps:to_list(V)),D+1,N-1), {[<<"m">>,L],R}.
enc_list([],_,N) -> {[],N};
enc_list([H|T],D,N) -> {A,N1}=enc(H,D,N), {B,N2}=enc_list(T,D,N1), {[A|B],N2}.

dec(_,D,N) when D > ?MAX_DEPTH; N < 1 -> error(limit);
dec([<<"b">>,B],_,N) when is_binary(B) -> {base64:decode(B),N-1};
dec([<<"a">>,B],_,N) when is_binary(B) -> {binary_to_existing_atom(B,utf8),N-1};
dec([<<"i">>,V],_,N) when is_integer(V), V >= -9007199254740991, V =< 9007199254740991 -> {V,N-1};
dec([<<"f">>,B],_,N) when is_binary(B) -> {binary_to_float(B),N-1};
%% Runs and attempts record the host's modules, the only atoms that are not Loom's
%% own. A later release of the host may no longer have them: their runs are still
%% read (and are incompatible), or one renamed module would stop the instance.
dec([<<"t">>,[[<<"a">>,Key],[<<"a">>,Name]]],_,N) when N > 2, is_binary(Name),
        (Key =:= <<"module">> orelse Key =:= <<"policy_module">>) ->
    {{binary_to_existing_atom(Key,utf8),host_module(Name)},N-3};
dec([Tag,L],D,N) when is_list(L) ->
    {Items,R}=dec_list(L,D+1,N-1),
    V=case Tag of <<"t">> -> list_to_tuple(Items); <<"l">> -> Items; <<"m">> -> maps:from_list(Items) end,
    {V,R}.
dec_list([],_,N) -> {[],N};
dec_list([H|T],D,N) -> {A,N1}=dec(H,D,N), {B,N2}=dec_list(T,D,N1), {[A|B],N2}.

%% A name, never code to load. Stored names cannot fill the atom table: past half
%% of it an unknown one is refused, as any other unknown atom always is.
host_module(Name) ->
    try binary_to_existing_atom(Name,utf8)
    catch error:badarg ->
        true = erlang:system_info(atom_count) * 2 < erlang:system_info(atom_limit),
        binary_to_atom(Name,utf8)
    end.

%% JSON nesting depth must stay within 150, outside strings, and the input must
%% end balanced and outside a string. Only brackets, braces, quotes and
%% backslashes matter, so walk just those, found by binary:matches (a scan in C):
%% every read decodes, and a byte-by-byte walk was most of its cost.
nesting(B) -> nesting(binary:matches(B, [<<"[">>,<<"]">>,<<"{">>,<<"}">>,<<"\"">>,<<"\\">>]), B, 0, false, -1).
%% Esc: the position of the byte a backslash in a string escapes.
nesting([], _, 0, false, _) -> ok;
nesting(_, _, D, _, _) when D > 150 -> error(depth);
nesting([{P,1}|T], B, D, S, Esc) ->
    case binary:at(B, P) of
        _ when P =:= Esc -> nesting(T, B, D, S, -1);
        $\\ when S -> nesting(T, B, D, S, P + 1);
        $" -> nesting(T, B, D, not S, Esc);
        C when not S, (C =:= $[ orelse C =:= ${) -> nesting(T, B, D + 1, S, Esc);
        C when not S, (C =:= $] orelse C =:= $}) -> nesting(T, B, D - 1, S, Esc);
        _ -> nesting(T, B, D, S, Esc)
    end.

size_bound(_,D,N,B) when D > ?MAX_DEPTH; N < 1; B < 0 -> error(limit);
size_bound(V,_,N,B) when is_binary(V) -> bounded(N-1,B-byte_size(V));
size_bound(V,_,N,B) when is_atom(V); is_integer(V); is_float(V) -> bounded(N-1,B-8);
size_bound(V,D,N,B) when is_tuple(V) -> size_list(tuple_to_list(V),D+1,N-1,B-8);
size_bound(V,D,N,B) when is_list(V) -> size_list(V,D+1,N-1,B-8);
size_bound(V,D,N,B) when is_map(V), map_size(V) =< 50000 ->
    size_list(maps:to_list(V),D+1,N-1,B-8).
size_list([],_,N,B) -> bounded(N,B);
size_list([H|T],D,N,B) -> {N1,B1}=size_bound(H,D,N,B),size_list(T,D,N1,B1).
bounded(N,B) when N >= 0,B >= 0 -> {N,B};
bounded(_,_) -> error(limit).
