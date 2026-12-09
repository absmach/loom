%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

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
            loom_store:discovery_runs(Store, Scope, maps:get(scan_limit, Query, 10000)) end) of
        {ok, Runs} ->
            Readable = [R || R = #{archived := false, id := Id} <- Runs, readable(Options, Context, Id)],
            collect(Kind, Readable, Store, Options, Context, Query);
        {error, Reason} -> loom_workflow:error_result(Reason)
    end.
%% The event feed is filtered, counted and paged by the store: only the page's
%% events are read in full, whatever the number of runs and events.
collect(events, Runs, Store, Options, Context, Query) ->
    Search = string:lowercase(maps:get(search, Query, <<>>)), Type = maps:get(type, Query, <<>>),
    case position(maps:get(cursor, Query)) of
        {ok, Offset, Snapshot} ->
            Limit = maps:get(limit, Query),
            Request = #{runs => [Id || #{id := Id} <- Runs],
                matched => [Id || #{id := Id, name := Name} <- Runs,
                    Search =:= <<>> orelse contains(Name, Search) orelse contains(Id, Search)],
                truncated => [Id || #{id := Id, truncated := true} <- Runs],
                type => Type, search => Search, offset => Offset, limit => Limit,
                budget => maps:get(event_scan_limit, Query, 10000)},
            case loom_store:read_transaction(Store, fun() -> loom_store:discovery_events(Store, Request) end) of
                {ok, #{total := Total, digest := Evidence, expired := Expired, events := Events}} ->
                    Digest = digest({events, maps:get(instance_id, Options), Context, Search, Type, Total, Evidence}),
                    case Snapshot =:= any orelse Snapshot =:= Digest of
                        true when Offset =< Total ->
                            Names = maps:from_list([{Id, Name} || #{id := Id, name := Name} <- Runs]),
                            Truncated = maps:from_keys(maps:get(truncated, Request), true),
                            %% Revocations between collection and response cannot leave old rows visible.
                            Entries = [row(E, Names, Truncated) || E <- Events,
                                readable(Options, Context, E#event.project_id)],
                            respond(Entries, Offset + length(Events), Total, Expired, Digest);
                        _ -> loom_workflow:error_result(stale_cursor)
                    end;
                {error, Reason} -> loom_workflow:error_result(Reason)
            end;
        changed -> loom_workflow:error_result(stale_cursor)
    end;
%% Scheduled runs: only runs that ever had a retry schedule are read in full.
collect(scheduled, Runs, Store, Options, Context, Query) ->
    Ids = [Id || #{id := Id, scheduled := true} <- Runs],
    Projects = loom_store:read_transaction(Store, fun() -> loom_store:workflow_projects(Store, Ids) end),
    Rows = lists:append([rows(P) || P0 <- Projects, {ok, P} <- [loom_workflow:visible(P0, Context)]]),
    Visible = [R || R <- Rows, readable(Options, Context, maps:get(workflow_id, R))],
    page(Visible, Options, Context, Query).
row(#event{project_id = Id, type = Type, at = At, payload = #{workflow_revision := Seq, data := Data}}, Names, Truncated) ->
    #{workflow_id => Id, name => maps:get(Id, Names), sequence => Seq, at_unix_ms => At,
        type => atom_to_binary(Type), actor_id => maps:get(<<"actor_id">>, Data, null),
        history_truncated => maps:is_key(Id, Truncated)}.
rows(P) ->
    W = loom_workflow:metadata(P), S = loom_retry_schedule:projection(W),
    case maps:get(status, S) of
        not_scheduled -> [];
        _ -> [S#{workflow_id => P#project.id, name => maps:get(name, maps:get(definition, W))}]
    end.
readable(Options, Context, Id) ->
    loom_authorization:check(Options, read, Context, #{workflow_id => Id}) =:= ok.
key(R) -> {maps:get(not_before_unix_ms, R), maps:get(workflow_id, R), maps:get(command_id, R)}.
page(Rows, Options, Context, Query) ->
    Search = string:lowercase(maps:get(search, Query, <<>>)),
    Filtered = [R || R <- Rows, matches(R, Search, maps:get(type, Query, <<>>))],
    Sorted = lists:sort(fun(A, B) -> key(A) < key(B) end, Filtered),
    Digest = digest({scheduled, maps:get(instance_id, Options), Context, Search, maps:get(type, Query, <<>>), Sorted}),
    case position(maps:get(cursor, Query)) of
        {ok, N, Snapshot} when N =< length(Sorted), Snapshot =:= any orelse Snapshot =:= Digest ->
            Entries = lists:sublist(lists:nthtail(N, Sorted), maps:get(limit, Query)),
            respond(Entries, N + length(Entries), length(Sorted), 0, Digest);
        _ -> loom_workflow:error_result(stale_cursor)
    end.
respond(Entries, Next, Total, Expired, Digest) ->
    Response = #{schema_version => 1, entries => Entries, total => Total,
        as_of_unix_ms => loom_clock:now_ms(), expired_workflows => Expired,
        has_more => Next < Total, next_cursor => cursor(Next, Digest)},
    case iolist_size(json:encode(Response)) =< 1048576 of
        true -> {ok, Response}; false -> loom_workflow:error_result(output_limit_exceeded)
    end.
digest(Term) ->
    binary:encode_hex(crypto:hash(sha256, term_to_binary(Term, [deterministic])), lowercase).
contains(V, Search) -> binary:match(string:lowercase(V), Search) =/= nomatch.
matches(R, Search, Type) ->
    Actual = maps:get(type, R, atom_to_binary(maps:get(status, R, unknown))),
    (Type =:= <<>> orelse Actual =:= Type) andalso
    (Search =:= <<>> orelse
        lists:any(fun(V) -> contains(V, Search) end, [maps:get(name, R), maps:get(workflow_id, R), Actual])).
cursor(N, Digest) -> base64:encode(iolist_to_binary(json:encode(#{offset => N, snapshot => Digest}))).
%% A cursor's offset and the snapshot digest it was issued for.
position(<<>>) -> {ok, 0, any};
position(Cursor) ->
    try json:decode(base64:decode(Cursor)) of
        #{<<"offset">> := N, <<"snapshot">> := Digest} = V
                when map_size(V) =:= 2, is_integer(N), N >= 0, N =< 10000, is_binary(Digest) -> {ok, N, Digest};
        _ -> changed
    catch _:_ -> changed end.
