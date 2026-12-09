%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Host-declared conversation/request correlation. No authority or accounting is
%% inherited between members, parents or children. All reads are scope-local.
-module(loom_sessions).
-include_lib("loom_store/include/loom_store.hrl").
-export([query/3]).

query(Instance, Context, Query) ->
    case loom_workflow:boundary(session_query, Context, Query) of
        ok ->
            Options = loom_instance:options(Instance),
            case loom_authorization:check(Options, list, Context, Query) of
                ok -> collect(Options, Context, Query);
                Error -> Error
            end;
        Error -> Error
    end.

collect(Options, Context, Query) ->
    Store = loom_services:store(Options), Scope = maps:get(scope, Context),
    Result = loom_store:read_transaction(Store, fun() ->
        case loom_store:workflow_query_range(Store, Scope, 0, 9007199254740991,
                maps:get(scan_limit, Query, 10000)) of
            {ok, Projects} -> {ok, [loom_workflow:summary(P) || P <- Projects,
                maps:get(scope, maps:get(context, loom_workflow:metadata(P))) =:= Scope],
                loom_clock:now_ms()};
            Error -> Error
        end
    end),
    case Result of
        {ok, Candidates, AsOf} ->
            Visible = [S || S <- Candidates, maps:get(session, S) =/= null,
                matches(S, Query), ok =:= loom_authorization:check(Options, read, Context,
                    #{workflow_id => maps:get(workflow_id, S)})],
            page(Visible, Options, Context, Query, AsOf);
        {error, Reason} -> loom_workflow:error_result(Reason)
    end.

matches(S, Query) -> case maps:find(session, Query) of
    error -> true;
    {ok, Session} -> maps:get(session, S) =:= Session
end.

page(Runs, Options, Context, Query, AsOf) ->
    Detail = maps:is_key(session, Query),
    case Detail andalso Runs =:= [] of
        true -> loom_workflow:error_result(not_found);
        false ->
            Rows = case Detail of
                true -> lists:sort(fun(A,B) -> run_key(A) < run_key(B) end, Runs);
                false -> groups(Runs)
            end,
            %% Elapsed durations advance without a durable change. Bind retained
            %% revisions instead, so normal polling doesn't invalidate a page.
            Evidence = lists:sort([maps:without([duration_ms], S) || S <- Runs]),
            Digest = binary:encode_hex(crypto:hash(sha256, term_to_binary(
                {maps:get(instance_id, Options), Context, maps:get(session, Query, null), Evidence},
                [deterministic])), lowercase),
            case offset(maps:get(cursor, Query), Digest) of
                {ok, N} when N =< length(Rows) ->
                    Entries = lists:sublist(lists:nthtail(N, Rows), maps:get(limit, Query)),
                    Next = N + length(Entries),
                    Base = #{schema_version => 1, as_of_unix_ms => AsOf, offset => N,
                        has_more => Next < length(Rows), next_cursor => cursor(Next, Digest),
                        total_sessions => length(groups(Runs)), total_runs => length(Runs)},
                    Response = case Detail of
                        true -> Base#{session => group(maps:get(session, Query), Runs), workflows => Entries};
                        false -> Base#{sessions => Entries}
                    end,
                    case iolist_size(json:encode(Response)) =< 1048576 of
                        true -> {ok, Response};
                        false -> loom_workflow:error_result(output_limit_exceeded)
                    end;
                _ -> loom_workflow:error_result(stale_cursor)
            end
    end.

run_key(S) -> {maps:get(created_at_unix_ms, S), maps:get(workflow_id, S)}.
groups(Runs) ->
    Groups = lists:foldl(fun(S, Acc) ->
        Key = maps:get(session, S), maps:update_with(Key, fun(V) -> [S|V] end, [S], Acc)
    end, #{}, Runs),
    lists:sort(fun(A,B) -> group_key(A) < group_key(B) end,
        [group(K,V) || {K,V} <- maps:to_list(Groups)]).
group_key(S) -> {-maps:get(updated_at_unix_ms, S), maps:get(namespace, S), maps:get(id, S)}.
group(Key, Runs) ->
    Counts = lists:foldl(fun(S, Acc) -> maps:update_with(maps:get(status,S), fun(N)->N+1 end, 1, Acc) end, #{}, Runs),
    Key#{run_count => length(Runs), counts => Counts,
        created_at_unix_ms => lists:min([maps:get(created_at_unix_ms,S) || S <- Runs]),
        updated_at_unix_ms => lists:max([maps:get(updated_at_unix_ms,S) || S <- Runs])}.

cursor(N, Digest) -> base64:encode(iolist_to_binary(json:encode(#{offset => N, snapshot => Digest}))).
offset(<<>>, _) -> {ok, 0};
offset(Cursor, Digest) ->
    try json:decode(base64:decode(Cursor)) of
        #{<<"offset">> := N, <<"snapshot">> := Digest} = V
                when map_size(V) =:= 2, is_integer(N), N >= 0, N =< 10000 -> {ok,N};
        _ -> changed
    catch _:_ -> changed end.
