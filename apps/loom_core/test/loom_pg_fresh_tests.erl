%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_pg_fresh_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").
-export([seed/1]).

postgres_test_() -> case os:getenv("LOOM_PG_ENGINE_TEST") of
    "1" -> {timeout, 90, fun postgres/0}; _ -> [] end.

postgres() ->
    Config = #{host => <<"127.0.0.1">>, port => list_to_integer(os:getenv("LOOM_PG_TEST_PORT")),
        database => <<"loom_pg3">>, username => <<"loom_runtime">>,
        password => list_to_binary(os:getenv("LOOM_PG_TEST_RUNTIME_PASSWORD")), tls => local},
    Writer = peer(),
    Saved = try
        {ok, _} = peer:call(Writer, loom_pg_fresh_fixture, start, [Config, <<"cold-engine">>]),
        Data = remote(Writer, ?MODULE, seed, []),
        Info = peer:call(Writer, loom_pg_fresh_fixture, info, []),
        ?assertEqual(5, maps:get(calls, Info)),
        OsPid = peer:call(Writer, os, getpid, []),
        _ = os:cmd("kill -KILL " ++ integer_to_list(list_to_integer(OsPid))),
        Data#{owner => Info}
    after catch peer:stop(Writer) end,
    Reader = peer(),
    try
        ?assertEqual(false, peer:call(Reader, code, is_loaded, [loom_workflow])),
        ?assertNot(peer:call(Reader, loom_pg_fresh_fixture, probe, [<<"host_only_fixture_atom_fresh_vm">>])),
        {ok, _} = peer:call(Reader, loom_pg_fresh_fixture, start, [Config, <<"cold-engine">>]),
        ?assertEqual(false, peer:call(Reader, code, is_loaded, [?MODULE])),
        New = peer:call(Reader, loom_pg_fresh_fixture, info, []),
        ?assert(maps:get(epoch, New) > maps:get(epoch, maps:get(owner, Saved))),
        ?assertEqual(0, maps:get(calls, New)),
        %% Decode the corpus before RPC sends any workflow/assertion terms.
        ?assertEqual(maps:get(vocabulary, Saved), peer:call(Reader, loom_pg_fresh_fixture, stored, [digest, <<"vocabulary">>])),
        ?assertEqual({error, invalid_store_encoding}, peer:call(Reader, loom_pg_fresh_fixture, stored, [read, <<"unknown-host">>])),
        ?assertNot(peer:call(Reader, loom_pg_fresh_fixture, probe, [<<"host_only_fixture_atom_fresh_vm">>])),
        verify(Reader, Saved)
    after catch peer:stop(Reader) end.

peer() ->
    Paths = lists:usort([filename:absname(P) || P <- code:get_path(), filelib:is_dir(P)]),
    {ok, Peer, _} = peer:start_link(#{connection => standard_io, args => ["+S", "2:2", "-pa" | Paths]}),
    unlink(Peer), Peer.
remote(Peer, Module, Function, Args) ->
    case peer:call(Peer, loom_pg_fresh_fixture, call, [Module, Function, Args], 30000) of
        {fixture_error, Class, Reason, Stack} -> erlang:raise(Class, Reason, Stack);
        Result -> Result
    end.

seed(I) ->
    DoneCommand = submission(<<"done">>, #{}),
    {ok, #{workflow_id := Done}} = loom_control:submit(I, context(), DoneCommand),
    Waiting = await(I, Done, waiting_for_approval),
    Gate = (maps:with([gate_id, candidate_digest, evidence_digest, policy_version],
        maps:get(gate, lists:last(maps:get(steps, Waiting)))))#{schema_version => 1, workflow_id => Done,
        command_id => <<"approve">>, expected_revision => maps:get(revision, Waiting),
        decision => approve, receipt_ref => <<"cold-receipt">>},
    {ok, GateReceipt} = loom_control:decide_gate(I, context(), Gate),
    _ = await(I, Done, completed),
    {ok, #{workflow_id := AtGate}} = loom_control:submit(I, context(), submission(<<"gate">>, #{})),
    _ = await(I, AtGate, waiting_for_approval),
    {ok, #{workflow_id := Running}} = loom_control:submit(I, context(), submission(<<"running">>, #{<<"mode">> => <<"wait">>})),
    Active = await(I, Running, running),
    Draft = hd(maps:get(steps, Active)),
    [Attempt] = maps:get(attempts, Draft), AId = maps:get(attempt_id, Attempt),
    AQ = #{schema_version => 1, workflow_id => Running, step_id => <<"draft">>, attempt_id => AId},
    Report = AQ#{command_id => <<"attribution">>, expected_revision => 0, reason => <<"Host report">>,
        measurements => #{schema_version => 1, status => reported,
            counters => [#{name => <<"input_tokens">>, unit => <<"tokens">>, value => 123}]},
        attribution => #{status => reported, identities => [#{kind => <<"model">>,
            name => <<"Synthetic host">>, source => <<"fixture">>}]}},
    {ok, _} = loom_control:report_attempt(I, context(), Report),
    Correction = Report#{command_id => <<"correction">>, expected_revision => 1,
        reason => <<"Delayed tokens">>, measurements => #{schema_version => 1, status => reported,
            counters => [#{name => <<"input_tokens">>, unit => <<"tokens">>, value => 125}]}},
    {ok, ReportReceipt} = loom_control:report_attempt(I, context(), Correction),
    {ok, Evidence} = loom_query:attempt(I, context(), AQ),
    {ok, Snapshot} = loom_query:get(I, context(), query(Done)),
    {ok, Events} = loom_query:events(I, context(), events(Done)),
    %% All atoms in the shipped apps, including rarely visited lifecycle fields.
    Atoms = lists:usort(lists:append([module_atoms(M) || App <- [loom_store, loom_core],
        {ok, Modules} <- [application:get_key(App, modules)], M <- Modules])),
    Store = loom_services:store(loom_instance:options(I)),
    ok = loom_store:put(Store, capacity_controls, #capacity_control{id = <<"vocabulary">>, data = Atoms}),
    ok = loom_store:put(Store, capacity_controls, #capacity_control{id = <<"unknown-host">>,
        data = #{host_only_fixture_atom_fresh_vm => true}}),
    #{done => Done, gate => AtGate, running => Running, submission => DoneCommand, snapshot => Snapshot,
        events => Events, decision => Gate, decision_receipt => GateReceipt, attempt => AQ,
        report => Correction, report_receipt => ReportReceipt, evidence => Evidence,
        vocabulary => crypto:hash(sha256, term_to_binary(Atoms, [deterministic]))}.

module_atoms(Module) ->
    {ok, {Module, [{atoms, Atoms}]}} = beam_lib:chunks(code:which(Module), [atoms]),
    [A || {_, A} <- Atoms].

verify(Peer, S) ->
    ?assertEqual({ok, maps:get(snapshot, S)}, remote(Peer, loom_query, get, [context(), query(maps:get(done, S))])),
    ?assertEqual({ok, maps:get(events, S)}, remote(Peer, loom_query, events, [context(), events(maps:get(done, S))])),
    %% Automatic restart recovery (the default): a run with nothing in flight keeps
    %% waiting at its gate; an embedded attempt that is not a journaled step cannot
    %% be safely repeated, so its run is suspended for an operator.
    ?assertMatch({ok, #{status := waiting_for_approval}},
        remote(Peer, loom_query, get, [context(), query(maps:get(gate, S))])),
    ?assertMatch({ok, #{status := suspended}},
        remote(Peer, loom_query, get, [context(), query(maps:get(running, S))])),
    {ok, Evidence} = remote(Peer, loom_query, attempt, [context(), maps:get(attempt, S)]),
    ?assertEqual(maps:get(attempt_report, maps:get(evidence, S)), maps:get(attempt_report, Evidence)),
    ?assertEqual(maps:get(measurements, maps:get(evidence, S)), maps:get(measurements, Evidence)),
    ?assertEqual({ok, (maps:get(report_receipt, S))#{duplicate => true}},
        remote(Peer, loom_control, report_attempt, [context(), maps:get(report, S)])),
    ?assertMatch({ok, _}, remote(Peer, loom_control, submit, [context(), maps:get(submission, S)])),
    ?assertEqual({ok, maps:get(decision_receipt, S)}, remote(Peer, loom_control, decide_gate, [context(), maps:get(decision, S)])),
    %% Check unknown atoms before loading the producer/assertion module below.
    ?assertNot(peer:call(Peer, loom_pg_fresh_fixture, probe, [<<"host_only_fixture_atom_fresh_vm">>])),
    ?assertEqual(0, maps:get(calls, peer:call(Peer, loom_pg_fresh_fixture, info, []))).

context() -> #{schema_version => 1, scope => #{application => <<"fixture">>, tenant => <<"t">>, resource => <<"doc">>},
    actor => #{id => <<"operator">>, authority_ref => <<"host">>}}.
query(Id) -> #{schema_version => 1, workflow_id => Id}.
events(Id) -> (query(Id))#{after_sequence => 0, limit => 100}.
submission(Id, Input) ->
    {ok, [D]} = file:consult("test/fixtures/embedded_workflow.term"),
    #{schema_version => 1, command_id => Id, host_run_id => Id,
        definition => D#{limits => (maps:get(limits, D))#{max_duration_ms => 300000}}, input => Input}.
await(I, Id, Status) -> await(I, Id, Status, 1000).
await(_, _, _, 0) -> error(await_timeout);
await(I, Id, Status, N) -> case loom_query:get(I, context(), query(Id)) of
    {ok, #{status := running, steps := [#{attempts := [#{status := running}]} | _]} = S} when Status =:= running -> S;
    {ok, #{status := Status} = S} when Status =/= running -> S;
    _ -> timer:sleep(10), await(I, Id, Status, N-1)
end.
