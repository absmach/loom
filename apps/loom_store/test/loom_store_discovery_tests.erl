%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Discovery reads (loom_store:discovery_runs/3, discovery_events/2) answer the
%% same on every store: run flags without decoding runs, and the event feed
%% filtered, counted and paged by the store. postgres/1 runs from
%% loom_pg_store_tests.
-module(loom_store_discovery_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_store.hrl").
-export([postgres/1]).

memory_test() -> {ok, H} = loom_store:open(<<"discovery-memory">>, ets), discovery(H).

postgres(Pool) ->
    {ok, H} = loom_store_pg:open(<<"discovery-sql">>, Pool),
    try
        discovery(H),
        %% Besides the page, only events whose sequence equals their event ID
        %% and whose type a transition may use are read in full (here r1's
        %% first revision and its task status note), within the budget.
        R = request([<<"r1">>, <<"r2">>, <<"r4">>]),
        ?assertMatch({ok, _}, loom_store:discovery_events(H, R#{budget => 2})),
        ?assertEqual({error, query_limit_exceeded}, loom_store:discovery_events(H, R#{budget => 1})),
        %% No run record is decoded, and no event besides those and the page:
        %% the same answers with every other payload unreadable.
        Runs = loom_store:discovery_runs(H, scope(), 4),
        {ok, Before} = loom_store:discovery_events(H, R#{limit => 1}),
        {loom_store_pg, #{instance := I}} = H,
        ok = loom_store:transaction(H, fun() ->
            {ok, 5} = loom_pg_tx:query(H, "UPDATE loom.workflows SET payload='poison' WHERE instance_id=$1", [I]),
            {ok, 6} = loom_pg_tx:query(H, "UPDATE loom.events SET payload='poison' WHERE instance_id=$1 "
                "AND event_id<>ALL($2::bigint[])", [I, [1, 3, 7]]), ok
        end),
        ?assertEqual(Runs, loom_store:discovery_runs(H, scope(), 4)),
        ?assertEqual({ok, Before}, loom_store:discovery_events(H, R#{limit => 1}))
    after loom_store_pg:close(H) end.

%% The migration's flags, read from tagged JSON, equal the ones written with
%% each record.
flags_test() ->
    lists:foreach(fun(W) ->
        P = #project{id = <<"f">>, status = active, planning_context = #{workflow => W}},
        ?assertEqual(loom_pg_records:discovery_flags(W), loom_pg_discovery_v19:flags(loom_pg_records:encode(P)))
    end, [#{}, #{event_history_floor => 0}, #{event_history_floor => 7, event_history_limit => 3},
        #{archive_digest => <<"h">>}, #{retry_schedule => #{status => completed}},
        #{retry_schedule => #{status => scheduled, command => #{step_id => <<"s">>}}},
        #{event_history_floor => 2, archive_digest => <<"h">>, retry_schedule => #{command => #{}},
            data => #{<<"event_history_floor">> => 9}}]).

scope() -> #{application => <<"app">>, tenant => <<"t">>, resource => <<"feed">>}.

run(Id, Scope, Name, Created, Extra) ->
    #project{id = Id, status = active, planning_context = #{workflow => Extra#{
        context => #{scope => Scope}, definition => #{name => Name}, created_at => Created, revision => 4}}}.

revision(Id, Run, Seq, Type, At) ->
    #event{id = Id, project_id = Run, type = Type, at = At,
        payload = #{workflow_revision => Seq, data => #{<<"actor_id">> => <<"user">>}}}.

request(Runs) ->
    #{runs => Runs, matched => Runs, truncated => [<<"r2">>], type => <<>>, search => <<>>,
        offset => 0, limit => 100, budget => 10000}.

discovery(H) ->
    Other = (scope())#{resource => <<"elsewhere">>},
    Runs = [run(<<"r1">>, scope(), <<"Alpha">>, 10, #{}),
        run(<<"r2">>, scope(), <<"beta">>, 11, #{event_history_floor => 2, event_history_limit => 2}),
        run(<<"r3">>, scope(), <<"gamma">>, 12, #{archive_digest => <<"h">>}),
        run(<<"r4">>, scope(), <<"delta">>, 13, #{retry_schedule => #{status => scheduled, command => #{}}}),
        run(<<"r5">>, Other, <<"alpha">>, 14, #{})],
    [ok = loom_store:put(H, projects, P) || P <- Runs],
    ?assertEqual({ok, [
        #{id => <<"r4">>, name => <<"delta">>, archived => false, truncated => false, scheduled => true},
        #{id => <<"r3">>, name => <<"gamma">>, archived => true, truncated => false, scheduled => false},
        #{id => <<"r2">>, name => <<"beta">>, archived => false, truncated => true, scheduled => false},
        #{id => <<"r1">>, name => <<"Alpha">>, archived => false, truncated => false, scheduled => false}]},
        loom_store:discovery_runs(H, scope(), 4)),
    ?assertEqual({error, query_limit_exceeded}, loom_store:discovery_runs(H, scope(), 3)),

    %% r1's first revision event has the event ID of its revision; two events
    %% carry no revision at all (one with a type a transition also uses).
    Events = [revision(1, <<"r1">>, 1, workflow_submitted, 100),
        #event{id = 2, project_id = <<"r1">>, type = capacity_granted, at = 1, payload = #{requester => <<"x">>}},
        #event{id = 3, project_id = <<"r1">>, type = task_status_changed, at = 1, payload = #{status => running}},
        revision(4, <<"r1">>, 2, step_completed, 102),
        revision(5, <<"r2">>, 3, step_completed, 102),
        revision(6, <<"r2">>, 4, workflow_failed, 103),
        revision(7, <<"r1">>, 3, workflow_completed, 104),
        revision(8, <<"r5">>, 1, workflow_submitted, 105)],
    [ok = loom_store:append_event(H, E) || E <- Events],
    Feed = fun(R) -> {ok, Result} = loom_store:discovery_events(H, R), Result end,
    Page = fun(R) -> [{E#event.project_id, maps:get(workflow_revision, E#event.payload)} || E <- maps:get(events, Feed(R))] end,
    All = request([<<"r1">>, <<"r2">>, <<"r4">>]),

    %% Newest first; ties on time by run, then by revision descending.
    ?assertEqual([{<<"r1">>, 3}, {<<"r2">>, 4}, {<<"r1">>, 2}, {<<"r2">>, 3}, {<<"r1">>, 1}], Page(All)),
    #{total := 5, expired := 1, digest := Digest, events := [First | _]} = Feed(All),
    ?assertEqual(revision(7, <<"r1">>, 3, workflow_completed, 104), First),
    ?assertEqual([{<<"r2">>, 4}, {<<"r1">>, 2}], Page(All#{offset => 1, limit => 2})),
    ?assertEqual([], Page(All#{offset => 5})),

    %% Runs not passed are not read; a type is matched exactly; a search
    %% matches the run (as `matched`) or a type containing it.
    ?assertEqual([{<<"r1">>, 3}, {<<"r1">>, 2}, {<<"r1">>, 1}], Page(All#{runs => [<<"r1">>]})),
    ?assertEqual([{<<"r1">>, 2}, {<<"r2">>, 3}], Page(All#{type => <<"step_completed">>})),
    ?assertEqual([{<<"r1">>, 3}, {<<"r1">>, 2}, {<<"r2">>, 3}],
        Page(All#{matched => [], search => <<"completed">>})),
    ?assertEqual([{<<"r2">>, 4}, {<<"r1">>, 2}, {<<"r2">>, 3}],
        Page(All#{matched => [<<"r2">>], search => <<"step">>})),
    ?assertMatch(#{total := 0, events := []}, Feed(All#{type => <<"nothing">>})),
    ?assertEqual(Digest, maps:get(digest, Feed(All#{limit => 1}))),

    %% The digest follows the matching events and their runs' truncation.
    ok = loom_store:append_event(H, revision(9, <<"r4">>, 1, workflow_submitted, 90)),
    Grown = maps:get(digest, Feed(All)),
    ?assertNotEqual(Digest, Grown),
    ?assertEqual(Grown, maps:get(digest, Feed(All))),
    ?assertNotEqual(Grown, maps:get(digest, Feed(All#{truncated => []}))),
    ?assertEqual(0, maps:get(expired, Feed(All#{truncated => []}))),
    ok.
