%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Bounded pages of contributors to one coherent aggregate. A cursor identifies
%% the data snapshot, query, instance and caller; it is never read authority.
-module(loom_contributors).
-export([page/5]).

page(Rows, Binding, Query, Aggregate, Enabled) ->
    case Enabled of
        false -> Aggregate;
        true ->
            Sorted = lists:sort(fun(A, B) -> key(A) < key(B) end, Rows),
            Digest = binary:encode_hex(crypto:hash(sha256,
                term_to_binary({Binding, Sorted}, [deterministic])), lowercase),
            Cursor = maps:get(contributor_cursor, Query, <<>>),
            case offset(Cursor, Digest) of
                {ok, N} when N =< length(Sorted) ->
                    Limit = maps:get(contributor_limit, Query, 25),
                    Page = lists:sublist(lists:nthtail(N, Sorted), Limit),
                    Next = N + length(Page),
                    Aggregate#{contributors => #{status => available, entries => Page,
                        offset => N, has_more => Next < length(Sorted), snapshot => Digest,
                        next_cursor => encode(Next, Digest)}};
                _ -> Aggregate#{contributors => #{status => snapshot_changed}}
            end
    end.

key(R) -> {maps:get(workflow_id, R), maps:get(step_id, R), maps:get(number, R), maps:get(attempt_id, R)}.
encode(N, Digest) -> base64:encode(iolist_to_binary(json:encode(#{offset => N, snapshot => Digest}))).
offset(<<>>, _) -> {ok, 0};
offset(Cursor, Digest) ->
    try json:decode(base64:decode(Cursor)) of
        #{<<"offset">> := N, <<"snapshot">> := Digest} = V
                when map_size(V) =:= 2, is_integer(N), N >= 0, N =< 200000 -> {ok, N};
        _ -> changed
    catch _:_ -> changed end.
