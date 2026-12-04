%% Scope-local discovery over retained workflow evidence. No new execution owner.
-module(loom_discovery).
-include_lib("loom_store/include/loom_store.hrl").
-export([query/4]).

query(Kind, Instance, Context, Query) ->
    case loom_workflow:boundary(discovery_query, Context, Query) of
        ok ->
            Options = loom_instance:options(Instance),
            case loom_authorization:check(Options, list, Context, Query) of
                ok -> collect(Kind, Options, Context, Query);
                Error -> Error
            end;
        Error -> Error
    end.
collect(Kind, Options, Context, Query) ->
    Store = loom_services:store(Options), Scope = maps:get(scope, Context),
    case loom_store:read_transaction(Store, fun() ->
        loom_store:workflow_query_range(Store, Scope, 0, 9007199254740991,
            maps:get(scan_limit, Query, 10000)) end) of
        {ok, Candidates} ->
            Ids = [P#project.id || P <- Candidates, readable(Options, Context, P#project.id)],
            Snapshot = loom_store:read_transaction(Store, fun() ->
                gather(Kind, Ids, Store, Context, maps:get(event_scan_limit, Query, 10000))
            end),
            case Snapshot of
                {ok, Rows, Expired} ->
                    %% Revocations between collection and response cannot leave old rows visible.
                    Visible = [R || R <- Rows, readable(Options, Context, maps:get(workflow_id, R))],
                    page(Kind, Visible, Expired, Options, Context, Query);
                {error, Reason} -> loom_workflow:error_result(Reason)
            end;
        {error, Reason} -> loom_workflow:error_result(Reason)
    end.
%% The candidates' full records in one store read, then (for the event feed)
%% their events a chunk of runs per read: a feed over many runs costs a few
%% reads, not two per run, and stops once its rows pass the budget.
gather(Kind, Ids, Store, Context, Budget) ->
    Projects = [P || P0 <- loom_store:workflow_projects(Store, Ids),
        {ok, P} <- [loom_workflow:visible(P0, Context)]],
    gather(Kind, Projects, Store, Budget, [], 0).
gather(_, [], _, _, Acc, Expired) -> {ok, lists:append(lists:reverse(Acc)), Expired};
gather(Kind, Projects, Store, Budget, Acc, Expired) ->
    {Chunk, Rest} = lists:split(min(200, length(Projects)), Projects),
    Events = case Kind of
        events -> loom_store:workflow_events(Store, [P#project.id || P <- Chunk]);
        scheduled -> #{}
    end,
    Collected = [rows(Kind, P, maps:get(P#project.id, Events, [])) || P <- Chunk],
    Rows = lists:append([R || {R, _} <- Collected]),
    case length(Rows) > Budget of
        true -> {error, query_limit_exceeded};
        false -> gather(Kind, Rest, Store, Budget - length(Rows), [Rows | Acc],
            Expired + lists:sum([Gone || {_, Gone} <- Collected]))
    end.
rows(events, P, Events) ->
    W = loom_workflow:metadata(P), Name = maps:get(name, maps:get(definition, W)),
    History = loom_event_history:projection(W),
    Rows = [#{workflow_id => P#project.id, name => Name, sequence => Seq,
              at_unix_ms => E#event.at, type => atom_to_binary(E#event.type),
              actor_id => maps:get(<<"actor_id">>, Data, null), history_truncated => maps:get(truncated, History)} ||
        E = #event{payload = #{workflow_revision := Seq, data := Data}} <- Events],
    {Rows, case maps:get(expired_through_sequence, History, 0) of N when is_integer(N), N > 0 -> 1; _ -> 0 end};
rows(scheduled, P, _) ->
    W = loom_workflow:metadata(P), S = loom_retry_schedule:projection(W),
    case maps:get(status, S) of
        not_scheduled -> {[], 0};
        _ -> {[S#{workflow_id => P#project.id, name => maps:get(name, maps:get(definition, W))}], 0}
    end.
readable(Options, Context, Id) ->
    loom_authorization:check(Options, read, Context, #{workflow_id => Id}) =:= ok.
key(events, R) -> {-maps:get(at_unix_ms, R), maps:get(workflow_id, R), -maps:get(sequence, R)};
key(scheduled, R) -> {maps:get(not_before_unix_ms, R), maps:get(workflow_id, R), maps:get(command_id, R)}.
page(Kind, Rows, _Expired, Options, Context, Query) ->
    Search = string:lowercase(maps:get(search, Query, <<>>)),
    Filtered = [R || R <- Rows, matches(R, Search, maps:get(type, Query, <<>>))],
    Sorted = lists:sort(fun(A, B) -> key(Kind, A) < key(Kind, B) end, Filtered),
    Digest = binary:encode_hex(crypto:hash(sha256, term_to_binary(
        {Kind, maps:get(instance_id, Options), Context, Search, maps:get(type, Query, <<>>), Sorted}, [deterministic])), lowercase),
    case offset(maps:get(cursor, Query), Digest) of
        {ok, N} when N =< length(Sorted) ->
            Entries = lists:sublist(lists:nthtail(N, Sorted), maps:get(limit, Query)), Next = N + length(Entries),
            Response = #{schema_version => 1, entries => Entries, total => length(Sorted),
                as_of_unix_ms => loom_clock:now_ms(), expired_workflows => length(lists:usort([maps:get(workflow_id, R) || R <- Rows, maps:get(history_truncated, R, false)])),
                has_more => Next < length(Sorted), next_cursor => cursor(Next, Digest)},
            case iolist_size(json:encode(Response)) =< 1048576 of
                true -> {ok, Response}; false -> loom_workflow:error_result(output_limit_exceeded)
            end;
        _ -> loom_workflow:error_result(stale_cursor)
    end.
matches(R, Search, Type) ->
    Actual = maps:get(type, R, atom_to_binary(maps:get(status, R, unknown))),
    (Type =:= <<>> orelse Actual =:= Type) andalso
    (Search =:= <<>> orelse
        lists:any(fun(V) -> binary:match(string:lowercase(V), Search) =/= nomatch end,
            [maps:get(name, R), maps:get(workflow_id, R), Actual])).
cursor(N, Digest) -> base64:encode(iolist_to_binary(json:encode(#{offset => N, snapshot => Digest}))).
offset(<<>>, _) -> {ok, 0};
offset(Cursor, Digest) ->
    try json:decode(base64:decode(Cursor)) of
        #{<<"offset">> := N, <<"snapshot">> := Digest} = V
                when map_size(V) =:= 2, is_integer(N), N >= 0, N =< 10000 -> {ok, N};
        _ -> changed
    catch _:_ -> changed end.
