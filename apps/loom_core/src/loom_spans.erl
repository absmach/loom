%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Explicit producer snapshots, never reconstructed from activity text/events.
%% Stored with the retained attempt, independently of the rolling log window.
-module(loom_spans).
-include_lib("loom_store/include/loom_store.hrl").
-export([valid/1, record/3, page/3]).
-define(LIMIT, 64).
-define(DEPTH, 8).

valid(S) when is_map(S), map_size(S) =:= 9 ->
    valid_fields(S, [<<"schema_version">>, <<"span_id">>, <<"parent_span_id">>, <<"kind">>,
        <<"name">>, <<"clock">>, <<"status">>, <<"started_at_unix_ms">>, <<"finished_at_unix_ms">>]);
valid(_) -> false.
valid_fields(S, Keys) ->
    lists:sort(maps:keys(S)) =:= lists:sort(Keys) andalso
    maps:get(<<"schema_version">>, S) =:= 1 andalso
    text(maps:get(<<"span_id">>, S), 128) andalso
    (maps:get(<<"parent_span_id">>, S) =:= null orelse text(maps:get(<<"parent_span_id">>, S), 128)) andalso
    lists:member(maps:get(<<"kind">>, S), [<<"model">>, <<"tool">>]) andalso
    text(maps:get(<<"name">>, S), 160) andalso
    lists:member(maps:get(<<"clock">>, S), [<<"producer_unix_ms">>, <<"adapter_observed_unix_ms">>]) andalso
    timestamp(maps:get(<<"started_at_unix_ms">>, S)) andalso
    case maps:get(<<"status">>, S) of
        <<"running">> -> maps:get(<<"finished_at_unix_ms">>, S) =:= null;
        Status -> lists:member(Status, [<<"completed">>, <<"failed">>, <<"cancelled">>]) andalso
            timestamp(maps:get(<<"finished_at_unix_ms">>, S))
    end.
text(V, Max) when is_binary(V), byte_size(V) > 0, byte_size(V) =< Max ->
    case unicode:characters_to_binary(V) of V -> byte_size(string:trim(V)) > 0; _ -> false end;
text(_, _) -> false.
timestamp(N) -> is_integer(N) andalso N >= 0 andalso N =< 9007199254740991.

record(History, #{metadata := #{<<"loom_span">> := Span}}, At) ->
    case valid(Span) of
        true -> retain(History, Span, At);
        false -> loom_workflow:error_result(invalid_span)
    end;
record(History, _, _) -> {ok, History}.

retain(History, Span, At) ->
    Rows = maps:get(spans, History, []), Id = maps:get(<<"span_id">>, Span),
    case [R || R = #{report := S} <- Rows, maps:get(<<"span_id">>, S) =:= Id] of
        [#{report := Span}] -> {ok, History};
        [#{report := Old} = Row] ->
            Immutable = [<<"schema_version">>, <<"span_id">>, <<"parent_span_id">>, <<"kind">>,
                <<"name">>, <<"clock">>, <<"started_at_unix_ms">>],
            case maps:get(<<"status">>, Old) =:= <<"running">> andalso
                 maps:with(Immutable, Old) =:= maps:with(Immutable, Span) andalso
                 maps:get(<<"status">>, Span) =/= <<"running">> of
                true ->
                    Updated = Row#{report => Span, received_at_unix_ms => At},
                    {ok, History#{spans => [case R =:= Row of true -> Updated; false -> R end || R <- Rows]}};
                false -> loom_workflow:error_result(span_conflict)
            end;
        [] when length(Rows) >= ?LIMIT -> loom_workflow:error_result(span_limit_reached);
        [] ->
            case parent_depth(maps:get(<<"parent_span_id">>, Span), Rows) of
                {ok, Depth} when Depth =< ?DEPTH ->
                    Row = #{report => Span, ordinal => length(Rows) + 1, depth => Depth,
                        received_at_unix_ms => At},
                    {ok, History#{spans => Rows ++ [Row]}};
                {ok, _} -> loom_workflow:error_result(span_depth_exceeded);
                error -> loom_workflow:error_result(span_parent_unavailable)
            end
    end.
parent_depth(null, _) -> {ok, 0};
parent_depth(Id, Rows) ->
    case [maps:get(depth, R) || R = #{report := S} <- Rows, maps:get(<<"span_id">>, S) =:= Id] of
        [Depth] -> {ok, Depth + 1};
        [] -> error
    end.

page(Store, Id, Query) ->
    H = case loom_store:get(Store, activity, Id) of
        {ok, #activity{data = Data}} -> Data;
        {error, not_found} -> #{}
    end,
    Rows = maps:get(spans, H, []), After = maps:get(after_sequence, Query), Limit = maps:get(limit, Query),
    Remaining = [R || R <- Rows, maps:get(ordinal, R) > After],
    Page = lists:sublist(Remaining, Limit),
    #{schema_version => 1, attempt_id => Id, spans => [project(R) || R <- Page],
        next_cursor => case Page of [] -> After; _ -> maps:get(ordinal, lists:last(Page)) end,
        has_more => length(Remaining) > Limit, total_spans => length(Rows),
        cursor_ahead => After > length(Rows), retained_limit => ?LIMIT,
        span_limit_reached => length(Rows) >= ?LIMIT,
        activity_capture_limit_reached => maps:get(next_sequence, H, 1) > 1024,
        coverage => instrumented_only}.
project(#{report := S, ordinal := N, depth := Depth, received_at_unix_ms := At}) ->
    Keys = [span_id, parent_span_id, kind, name, clock, status, started_at_unix_ms, finished_at_unix_ms],
    P = maps:from_list([{K, maps:get(atom_to_binary(K), S)} || K <- Keys]),
    Start = maps:get(started_at_unix_ms, P), Finish = maps:get(finished_at_unix_ms, P),
    P#{ordinal => N, depth => Depth, received_at_unix_ms => At,
        duration_ms => case is_integer(Finish) andalso Finish >= Start of true -> Finish - Start; false -> null end}.
