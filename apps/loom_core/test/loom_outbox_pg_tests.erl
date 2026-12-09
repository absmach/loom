%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_outbox_pg_tests).
-include_lib("eunit/include/eunit.hrl").
-export([runtime/1, envelope/1, callbacks/1, count/1, unknown/1, fault/1]).

postgres_test_() -> case os:getenv("LOOM_PG_OUTBOX_TEST") of
    "1" -> {setup, fun setup/0, fun cleanup/1, fun(Pools) ->
        [{Name, {timeout, 40, fun() -> Fun(Pools) end}} || {Name, Fun} <- [
            {"lifecycle", fun lifecycle/1},
            {"lost_acknowledgement", fun lost_acknowledgement/1},
            {"cancellation_race", fun cancellation_race/1},
            {"authorization_and_evidence", fun authorization_and_evidence/1},
            {"limits_and_deadlines", fun limits_and_deadlines/1},
            {"running_and_backoff", fun running_and_backoff/1},
            {"dispatcher_death", fun dispatcher_death/1},
            {"invalid_options", fun invalid_options/1},
            {"concurrent_admission_and_schema", fun concurrent_admission_and_schema/1},
            {"uncertain_commits", fun uncertain_commits/1},
            {"paged_candidates_and_reopen", fun paged_candidates_and_reopen/1},
            {"fresh_vm_recovery", fun fresh_vm_recovery/1}]]
    end}; _ -> [] end.


lifecycle(Pools) -> test(Pools, fun(H, Receiver) ->
    E = envelope(<<"lifecycle">>),
    ?assertEqual({error, not_found}, loom_outbox_pg:inspect(H, E)),
    ?assertEqual({error, not_found}, loom_outbox_pg:request_cancel(H, E)),
    {ok, Queued} = enqueue(H, E),
    ?assertMatch(#{state := pending, attempts := 0, result := undefined}, Queued),
    ?assertEqual({ok, Queued}, enqueue(H, E)),
    ?assertEqual({ok, [Queued]}, loom_outbox_pg:pending(H, 1)),
    ?assertEqual({error, binding_conflict}, loom_outbox_pg:enqueue(H, E, <<"changed">>)),
    ?assertEqual({error, binding_conflict}, enqueue(H, E#{generation => 2})),
    ?assertEqual({error, invalid_input_digest}, enqueue(H, E#{input => #{}})),
    ?assertEqual({error, unsupported_effect}, enqueue(H, E#{effect => uncertain_mutation})),
    ?assertEqual({error, not_found}, loom_outbox_pg:inspect(H,
        E#{scope => (maps:get(scope, E))#{tenant => <<"other">>}})),
    {ok, Done} = loom_outbox_pg:dispatch(H, E, callbacks(Receiver)),
    ?assertMatch(#{state := settled, attempts := 1, result := #{outcome := completed}}, Done),
    NoCall = #{authorize => fun(_, _, _) -> error(repeated) end,
        deliver => fun(_, _, _) -> error(repeated) end, verify => fun(_, _, _, _) -> error(repeated) end},
    ?assertEqual({ok, Done}, loom_outbox_pg:dispatch(H, E, NoCall)),
    ?assertEqual({ok, Done}, loom_outbox_pg:request_cancel(H, E)),
    ?assertEqual({ok, []}, loom_outbox_pg:pending(H, 100)),
    ?assertEqual(1, count(E))
end).

lost_acknowledgement(Pools) -> test(Pools, fun(H, Receiver) ->
    E = envelope(<<"lost-ack">>), {ok, _} = enqueue(H, E),
    C = callbacks(Receiver), Deliver = maps:get(deliver, C),
    Lost = C#{deliver => fun(A, D, Original) ->
        ?assertNot(loom_pg_tx:active()), {ok, _} = Deliver(A, D, Original), {error, lost}
    end},
    {ok, Unknown} = loom_outbox_pg:dispatch(H, E, Lost),
    ?assertMatch(#{state := uncertain, result := undefined, last_error := delivery_failed, attempts := 1}, Unknown),
    ?assertEqual(1, count(E)),
    {ok, Done} = loom_outbox_pg:dispatch(H, E, C),
    ?assertMatch(#{state := settled, attempts := 2, result := #{output := #{<<"writes">> := 1}}}, Done),
    ?assertEqual(1, count(E))
end).

cancellation_race(Pools) -> test(Pools, fun(H, Receiver) ->
    [cancellation_race(H, Receiver, Order) || Order <- [fence_first, completion_first]]
end).

cancellation_race(H, Receiver, Order) ->
    E = envelope(atom_to_binary(Order)), {ok, _} = enqueue(H, E),
    Parent = self(), Ref = make_ref(), C = callbacks(Receiver), Deliver = maps:get(deliver, C),
    Blocked = C#{deliver => fun(A, D, Original) ->
        case Order of completion_first -> Deliver(A, D, Original); fence_first -> ok end,
        Parent ! {Ref, waiting, self()}, receive release -> ok end,
        Deliver(A, D, Original)
    end},
    {Caller, Monitor} = spawn_monitor(fun() -> Parent ! {Ref, loom_outbox_pg:dispatch(H, E, Blocked)} end),
    Worker = receive {Ref, waiting, P} -> P after 2000 -> error(delivery_not_started) end,
    ?assertEqual({error, busy}, loom_outbox_pg:dispatch(H, E, C)),
    {ok, Intent} = loom_outbox_pg:request_cancel(H, E),
    ?assertMatch(#{intent := fence, state := uncertain, fence_attempts := 0}, Intent),
    ?assertEqual({ok, Intent}, loom_outbox_pg:request_cancel(H, E)),
    {ok, Final} = loom_outbox_pg:dispatch(H, E, C),
    Worker ! release,
    receive {Ref, R} -> ?assertEqual({error, stale_delivery}, R) after 2000 -> error(stale_result_timeout) end,
    receive {'DOWN', Monitor, process, Caller, normal} -> ok after 2000 -> error(caller_timeout) end,
    ?assertEqual({ok, Final}, loom_outbox_pg:inspect(H, E)),
    case Order of
        fence_first -> ?assertMatch(#{result := #{outcome := cancelled}}, Final), ?assertEqual(0, count(E));
        completion_first -> ?assertMatch(#{result := #{outcome := completed}}, Final), ?assertEqual(1, count(E))
    end.

authorization_and_evidence(Pools) -> test(Pools, fun(H, Receiver) ->
    C = callbacks(Receiver), E = envelope(<<"denied">>), {ok, _} = enqueue(H, E),
    {ok, #{state := uncertain, last_error := forbidden}} = loom_outbox_pg:dispatch(H, E,
        C#{authorize => fun(_, _, _) -> denied end, deliver => fun(_, _, _) -> error(must_not_deliver) end}),
    ?assertEqual(0, count(E)),
    %% Current authority is rechecked after verification, not cached from enqueue.
    Gate = atomics:new(1, []),
    {ok, #{state := uncertain, result := undefined, last_error := forbidden}} = loom_outbox_pg:dispatch(H, E,
        C#{authorize => fun(_, _, _) -> case atomics:add_get(Gate, 1, 1) of 1 -> ok; _ -> denied end end}),
    ?assertEqual(1, count(E)),
    {ok, #{state := settled}} = loom_outbox_pg:dispatch(H, E, C),
    Bad = envelope(<<"forged">>), {ok, _} = enqueue(H, Bad),
    {ok, #{state := uncertain, last_error := unverified_result}} = loom_outbox_pg:dispatch(H, Bad,
        C#{verify => fun(_, _, _, _) -> false end}),
    {ok, #{state := uncertain, last_error := invalid_result}} = loom_outbox_pg:dispatch(H, Bad,
        C#{deliver => fun(_, _, _) -> loom_effects_pg:inspect(Receiver, E) end}),
    {ok, #{state := uncertain, last_error := callback_failed}} = loom_outbox_pg:dispatch(H, Bad,
        C#{verify => fun(_, _, _, _) -> error(private_detail) end}),
    Cleanup = envelope(<<"cleanup-authority">>), {ok, _} = enqueue(H, Cleanup),
    CleanupOnly = C#{authorize => fun(fence, _, _) -> ok; (_, _, _) -> denied end},
    {ok, #{last_error := forbidden}} = loom_outbox_pg:dispatch(H, Cleanup, CleanupOnly),
    {ok, _} = loom_outbox_pg:request_cancel(H, Cleanup),
    {ok, #{state := settled, result := #{outcome := cancelled}}} = loom_outbox_pg:dispatch(H, Cleanup, CleanupOnly),
    ?assertEqual(0, count(Cleanup))
end).

limits_and_deadlines(Pools) -> test(Pools, fun(_, Receiver) ->
    Config = #{limit => 1, max_attempts => 1, retry_delay_ms => 0, timeout_ms => 100},
    {ok, H} = open_outbox(bounded_outbox, Config),
    E = envelope(<<"bounded">>), {ok, _} = enqueue(H, E),
    ?assertEqual({error, capacity_exhausted}, enqueue(H, envelope(<<"full">>))),
    C = callbacks(Receiver),
    {ok, #{last_error := callback_timeout, attempts := 1}} = loom_outbox_pg:dispatch(H, E,
        C#{deliver => fun(_, _, _) -> receive never -> ok end end}),
    ?assertEqual({error, attempts_exhausted}, loom_outbox_pg:dispatch(H, E, C)),
    ?assertEqual({ok, []}, loom_outbox_pg:pending(H, 10)),
    {ok, _} = loom_outbox_pg:request_cancel(H, E),
    {ok, #{state := settled, fence_attempts := 1, result := #{outcome := cancelled}}} =
        loom_outbox_pg:dispatch(H, E, C),
    ?assertEqual({error, capacity_exhausted}, enqueue(H, envelope(<<"still-full">>))),
    ?assertEqual({error, incompatible_namespace}, open_outbox(bounded_outbox, Config#{limit => 2})),
    {ok, DeadlineH} = open_outbox(deadline_outbox, #{retry_delay_ms => 0}),
    Expired = (envelope(<<"expired">>))#{deadline_unix_ms => 1},
    ?assertEqual({error, deadline_exceeded}, enqueue(DeadlineH, Expired)),
    Expiring = (envelope(<<"expiring">>))#{deadline_unix_ms => erlang:system_time(millisecond) + 1000},
    {ok, _} = enqueue(DeadlineH, Expiring), timer:sleep(1100),
    InspectOnly = C#{deliver => fun(inspect, _, Original) -> loom_effects_pg:inspect(Receiver, Original) end},
    {ok, #{state := uncertain, last_error := delivery_failed}} = loom_outbox_pg:dispatch(DeadlineH, Expiring, InspectOnly),
    ?assertEqual(0, count(Expiring)),
    {ok, _} = loom_outbox_pg:request_cancel(DeadlineH, Expiring),
    {ok, #{result := #{outcome := cancelled}}} = loom_outbox_pg:dispatch(DeadlineH, Expiring, C)
end).

running_and_backoff(Pools) -> test(Pools, fun(_, Receiver) ->
    {ok, H} = open_outbox(backoff_outbox, #{retry_delay_ms => 500}),
    E = envelope(<<"running">>), {ok, _} = enqueue(H, E), C = callbacks(Receiver),
    {ok, #{state := uncertain, result := #{outcome := running}}} = loom_outbox_pg:dispatch(H, E,
        C#{deliver => fun(deliver, _, Original) -> loom_effects_pg:accept(Receiver, Original) end}),
    ?assertEqual({error, not_due}, loom_outbox_pg:dispatch(H, E, C)),
    ?assertEqual({ok, []}, loom_outbox_pg:pending(H, 1)),
    {ok, Completed} = execute(Receiver, E), timer:sleep(510),
    {ok, [_]} = loom_outbox_pg:pending(H, 1),
    {ok, #{state := settled, result := Completed}} = loom_outbox_pg:dispatch(H, E,
        C#{deliver => fun(inspect, _, Original) -> loom_effects_pg:inspect(Receiver, Original) end})
end).

dispatcher_death(Pools) -> test(Pools, fun(H, Receiver) ->
    E = envelope(<<"dispatcher-died">>), {ok, _} = enqueue(H, E),
    Parent = self(), Ref = make_ref(), C = callbacks(Receiver),
    {Caller, Monitor} = spawn_monitor(fun() -> loom_outbox_pg:dispatch(H, E,
        C#{deliver => fun(_, _, Original) ->
            {ok, _} = execute(Receiver, Original), Parent ! {Ref, self()}, receive never -> ok end
        end}) end),
    Worker = receive {Ref, P} -> P after 2000 -> error(not_started) end,
    WorkerMonitor = monitor(process, Worker), exit(Caller, kill),
    receive {'DOWN', Monitor, process, Caller, killed} -> ok after 2000 -> error(caller_alive) end,
    receive {'DOWN', WorkerMonitor, process, Worker, killed} -> ok after 2000 -> error(worker_alive) end,
    ?assertMatch({ok, #{state := uncertain, attempts := 1, result := undefined}}, loom_outbox_pg:inspect(H, E)),
    ?assertEqual({error, busy}, loom_outbox_pg:dispatch(H, E, C)),
    timer:sleep(2100),
    {ok, #{state := settled, attempts := 2}} = loom_outbox_pg:dispatch(H, E, C),
    ?assertEqual(1, count(E))
end).

invalid_options(Pools) -> test(Pools, fun(H, _) ->
    [ ?assertEqual({error, invalid_options}, open_outbox(invalid_outbox, C)) ||
        C <- [#{limit => 0}, #{unknown => 1}, #{max_attempts => 33}, #{timeout_ms => 0}, #{retry_delay_ms => -1}]],
    ?assertEqual({error, invalid_options}, loom_outbox_pg:open(get(sender_pool), <<>>, #{})),
    E = envelope(<<"invalid">>),
    ?assertEqual({error, invalid_callbacks}, loom_outbox_pg:dispatch(H, E, #{})),
    ?assertEqual({error, invalid_destination}, loom_outbox_pg:enqueue(H, E, <<255>>)),
    ?assertEqual({error, invalid_options}, loom_outbox_pg:pending(H, 101)),
    Input = #{<<"large">> => binary:copy(<<"x">>, 65536)},
    {ok, Digest} = loom_protocol:digest(payload, #{schema_version => 1, value => Input}),
    ?assertEqual({error, envelope_too_large}, enqueue(H, E#{input => Input, input_digest => Digest})),
    {ok, {error, nested_transaction}} = loom_pg_host_tx:run(get(sender_pool), fun(_) -> enqueue(H, E) end),
    {ok, {error, nested_transaction}} = loom_pg_host_tx:run(get(sender_pool), fun(_) -> open_outbox(nested_outbox, #{}) end)
end).

concurrent_admission_and_schema(Pools) -> test(Pools, fun(_, _) ->
    {ok, H} = open_outbox(admission_outbox, #{limit => 1}),
    Parent = self(), Ref = make_ref(),
    Jobs = [spawn_monitor(fun() -> receive go -> ok end, Parent ! {Ref, enqueue(H, envelope(Id))} end)
        || Id <- [<<"left">>, <<"right">>]],
    [P ! go || {P, _} <- Jobs],
    Results = [receive {Ref, R} -> R after 2000 -> error(admission_timeout) end || _ <- Jobs],
    ?assertEqual(1, length([R || {ok, R} <- Results])),
    ?assertEqual(1, length([full || {error, capacity_exhausted} <- Results])),
    [receive {'DOWN', M, process, P, normal} -> ok after 2000 -> error(caller_timeout) end || {P, M} <- Jobs],
    {ok, [Row]} = loom_outbox_pg:pending(H, 1), E = maps:get(envelope, Row),
    {loom_outbox_pg, Pool, Namespace} = H,
    {ok, Key} = loom_pg_codec:encode(maps:with([instance_id, scope, operation_id], E)),
    {ok, ok} = loom_pg_host_tx:run(Pool, fun(Tx) ->
        {ok, _, [{Bytes}]} = loom_pg_host_tx:query(Tx, "SELECT payload FROM loom.outbox WHERE namespace=$1 AND operation_key=$2", [Namespace, Key]),
        {ok, Stored} = loom_pg_codec:decode(Bytes), {ok, Broken} = loom_pg_codec:encode(Stored#{state => settled}),
        {ok, 1} = loom_pg_host_tx:query(Tx, "UPDATE loom.outbox SET payload=$3 WHERE namespace=$1 AND operation_key=$2", [Namespace, Key, Broken]), ok
    end),
    ?assertEqual({error, incompatible_record}, loom_outbox_pg:inspect(H, E)),
    ?assertEqual({error, incompatible_record}, loom_outbox_pg:pending(H, 1)),
    {ok, ok} = loom_pg_host_tx:run(Pool, fun(Tx) ->
        {ok, Broken} = loom_pg_codec:encode(#{version => 2}),
        {ok, 1} = loom_pg_host_tx:query(Tx, "UPDATE loom.outbox_namespaces SET payload=$2 WHERE namespace=$1", [Namespace, Broken]), ok
    end),
    ?assertEqual({error, incompatible_namespace}, open_outbox(admission_outbox, #{limit => 1}))
end).

callbacks(Receiver) -> #{authorize => fun(_, _, _) -> ok end,
    deliver => fun
        (deliver, _, E) -> execute(Receiver, E);
        (inspect, _, E) -> loom_effects_pg:inspect(Receiver, E);
        (fence, _, E) -> loom_effects_pg:fence(Receiver, E)
    end,
    verify => fun(_, _, E, R) -> loom_effects_pg:inspect(Receiver, E) =:= {ok, R} end}.

execute(Receiver, E) ->
    case loom_effects_pg:accept(Receiver, E) of
        {ok, #{outcome := running}} -> loom_effects_pg:complete(Receiver, E, fun(Tx) ->
            {ok, 1, _, [{N}]} = loom_effects_pg:query(Tx,
                "INSERT INTO public.host_values(key,value) VALUES($1,1) ON CONFLICT(key) DO UPDATE SET value=host_values.value+1 RETURNING value",
                [maps:get(operation_id, E)]), #{<<"writes">> => N}
        end);
        Result -> Result
    end.
count(E) ->
    loom_pg_pool:with_connection(get(receiver_pool), fun(P) ->
        case loom_pg_connection:query(P, "SELECT value FROM public.host_values WHERE key=$1", [maps:get(operation_id, E)]) of
            {ok, _, []} -> 0; {ok, _, [{N}]} -> N
        end
    end).
envelope(Id) -> loom_host_test_fixture:envelope(Id).
enqueue(H, E) -> loom_outbox_pg:enqueue(H, E, <<"receiver">>).
open_outbox(Name, Config) -> loom_outbox_pg:open(get(sender_pool), atom_to_binary(Name), Config).
test({Sender, ReceiverPool}, Fun) ->
    put(sender_pool, Sender), put(receiver_pool, ReceiverPool),
    Namespace = integer_to_binary(erlang:unique_integer([positive])),
    {ok, Receiver} = loom_effects_pg:open(ReceiverPool, Namespace, 100),
    {ok, H} = loom_outbox_pg:open(Sender, Namespace, #{retry_delay_ms => 0, timeout_ms => 1000}),
    Fun(H, Receiver).

setup() ->
    {ok, _} = application:ensure_all_started(loom_core),
    [begin
        C = config(DB, "LOOM_PG_TEST_MIGRATOR_PASSWORD", <<"loom_migrator">>),
        {ok, _} = loom_pg_migrations:migrate(C),
        ok = loom_pg_migrations:grant_runtime(C, <<"loom_runtime">>)
    end || DB <- [<<"loom_pg4_sender">>, <<"loom_pg4_receiver">>]],
    {ok, P} = loom_pg_connection:open(config(<<"loom_pg4_receiver">>, "LOOM_PG_TEST_MIGRATOR_PASSWORD", <<"loom_migrator">>)),
    try
        {ok, _, _} = loom_pg_connection:query(P, "CREATE TABLE public.host_values(key bytea PRIMARY KEY, value integer NOT NULL)", []),
        {ok, _, _} = loom_pg_connection:query(P, "GRANT SELECT,INSERT,UPDATE,DELETE ON public.host_values TO loom_runtime", [])
    after epgsql:close(P) end,
    {ok, Sender} = loom_pg_pool:start(loom_pg_sender_pool, runtime(<<"loom_pg4_sender">>)),
    {ok, Receiver} = loom_pg_pool:start(loom_pg_receiver_pool, runtime(<<"loom_pg4_receiver">>)),
    {Sender, Receiver}.
cleanup({Sender, Receiver}) -> loom_pg_pool:stop(Sender), loom_pg_pool:stop(Receiver).
runtime(DB) -> config(DB, "LOOM_PG_TEST_RUNTIME_PASSWORD", <<"loom_runtime">>).
config(DB, Var, User) -> #{host => <<"127.0.0.1">>, port => list_to_integer(os:getenv("LOOM_PG_TEST_PORT")),
    database => DB, username => User, password => list_to_binary(os:getenv(Var)), tls => local,
    pool_size => 4, statement_timeout_ms => 3000, lock_timeout_ms => 2000, transaction_timeout_ms => 15000}.

uncertain_commits(Pools = {_, ReceiverPool}) -> test(Pools, fun(_, _) ->
    Cfg = (runtime(<<"loom_pg4_sender">>))#{port => list_to_integer(os:getenv("LOOM_PG_OUTBOX_PROXY_PORT"))},
    {ok, ProxyPool} = loom_pg_pool:start(loom_pg_outbox_proxy_pool, Cfg),
    try [begin
        Id = atom_to_binary(Mode), NS = <<"fault-", Id/binary>>,
        E0 = envelope(NS), Input = #{<<"fault">> => <<"loom_pg3_hold_commit_reply">>},
        {ok, Digest} = loom_protocol:digest(payload, #{schema_version => 1, value => Input}),
        E = E0#{input => Input, input_digest => Digest},
        {ok, H} = loom_outbox_pg:open(ProxyPool, NS, #{retry_delay_ms => 0, timeout_ms => 200}),
        {ok, Direct} = loom_outbox_pg:open(get(sender_pool), NS, #{retry_delay_ms => 0, timeout_ms => 200}),
        {ok, Receiver} = loom_effects_pg:open(ReceiverPool, NS, 10),
        Callbacks = callbacks(Receiver),
        case Mode of
            enqueue ->
                unknown(fun() -> fault(arm), enqueue(H, E) end),
                ?assertMatch({ok, #{attempts := 0, state := pending}}, loom_outbox_pg:inspect(Direct, E));
            claim ->
                {ok, _} = enqueue(H, E), Counter = atomics:new(1, []),
                unknown(fun() -> fault(arm), loom_outbox_pg:dispatch(H, E,
                    Callbacks#{authorize => fun(_, _, _) -> atomics:add_get(Counter, 1, 1), ok end}) end),
                ?assertEqual(0, atomics:get(Counter, 1)),
                {ok, Claimed} = loom_outbox_pg:inspect(Direct, E),
                ?assertMatch(#{attempts := 1, state := uncertain, result := undefined}, Claimed),
                ?assertEqual({ok, []}, loom_outbox_pg:pending(Direct, 1)),
                wait_expiry(Claimed),
                ?assertMatch({ok, #{attempts := 2, state := settled}}, loom_outbox_pg:dispatch(Direct, E, Callbacks)),
                ?assertEqual(1, count(E));
            finish ->
                {ok, _} = enqueue(H, E), Verify = maps:get(verify, Callbacks),
                unknown(fun() -> loom_outbox_pg:dispatch(H, E, Callbacks#{verify => fun(A, D, Original, Result) ->
                    true = Verify(A, D, Original, Result), fault(arm), true end}) end),
                ?assertMatch({ok, #{attempts := 1, state := settled}}, loom_outbox_pg:inspect(Direct, E)),
                ?assertMatch({ok, #{attempts := 1, state := settled}}, loom_outbox_pg:dispatch(Direct, E, Callbacks)),
                ?assertEqual(1, count(E));
            cancel ->
                {ok, _} = enqueue(H, E),
                unknown(fun() -> fault(arm), loom_outbox_pg:request_cancel(H, E) end),
                ?assertMatch({ok, #{intent := fence, fence_attempts := 0}}, loom_outbox_pg:inspect(Direct, E)),
                ?assertMatch({ok, #{fence_attempts := 1, result := #{outcome := cancelled}}}, loom_outbox_pg:dispatch(Direct, E, Callbacks)),
                ?assertEqual(0, count(E))
        end
    end || Mode <- [enqueue, claim, finish, cancel]]
    after loom_pg_pool:stop(ProxyPool) end
end).
unknown(Fun) ->
    Before = fault(status), Parent = self(), Ref = make_ref(),
    {Pid, M} = spawn_monitor(fun() -> Parent ! {Ref, Fun()} end),
    await_commit(Before, 1000), fault(release),
    receive {Ref, R} -> ?assertEqual({error, durability_unknown}, R) after 5000 -> error(unknown_timeout) end,
    receive {'DOWN', M, process, Pid, normal} -> ok after 1000 -> error(fault_worker_failed) end.
await_commit(_, 0) -> error(commit_not_observed);
await_commit(Before, N) -> case fault(status) of
    Before -> timer:sleep(10), await_commit(Before, N - 1);
    After when After =:= Before + 1 -> ok
end.
fault(Command) ->
    Port = list_to_integer(os:getenv("LOOM_PG_OUTBOX_CONTROL_PORT")),
    {ok, Socket} = gen_tcp:connect("127.0.0.1", Port, [binary, {active, false}, {packet, line}], 2000),
    try ok = gen_tcp:send(Socket, [atom_to_binary(Command), <<"\n">>]),
        {ok, Value} = gen_tcp:recv(Socket, 0, 2000), binary_to_integer(string:trim(Value))
    after gen_tcp:close(Socket) end.
wait_expiry(#{claim_expires_unix_ms := Until}) -> timer:sleep(max(0, Until - erlang:system_time(millisecond) + 20)).

paged_candidates_and_reopen(Pools = {Sender, _}) -> test(Pools, fun(_, Receiver) ->
    Config = #{limit => 130, max_attempts => 1, retry_delay_ms => 0, timeout_ms => 1000},
    {ok, H} = loom_outbox_pg:open(Sender, <<"many">>, Config),
    Envelopes = [envelope(<<"page-", (integer_to_binary(N))/binary>>) || N <- lists:seq(1, 120)],
    [{ok, _} = enqueue(H, E) || E <- Envelopes],
    {ok, Rows} = loom_outbox_pg:pending(H, 100), ?assertEqual(100, length(Rows)),
    {ok, SameRows} = loom_outbox_pg:pending(H, 100), ?assertEqual(Rows, SameRows),
    [Done, Exhausted | _] = [maps:get(envelope, R) || R <- Rows],
    C = callbacks(Receiver), {ok, _} = loom_outbox_pg:dispatch(H, Done, C),
    {ok, _} = loom_outbox_pg:dispatch(H, Exhausted, C#{authorize => fun(_, _, _) -> denied end}),
    {ok, Selected} = loom_outbox_pg:pending(H, 100),
    ?assertEqual(100, length(Selected)),
    ?assertNot(lists:any(fun(R) -> lists:member(maps:get(envelope, R), [Done, Exhausted]) end, Selected)),
    {ok, Another} = loom_pg_pool:start(loom_pg_reopened_sender, runtime(<<"loom_pg4_sender">>)),
    try
        {ok, Reopened} = loom_outbox_pg:open(Another, <<"many">>, Config),
        ?assertEqual({error, attempts_exhausted}, loom_outbox_pg:dispatch(Reopened, Exhausted, C)),
        ?assertMatch({ok, #{state := settled, attempts := 1}}, loom_outbox_pg:dispatch(Reopened, Done, C)),
        ?assertEqual({ok, Selected}, loom_outbox_pg:pending(Reopened, 100))
    after loom_pg_pool:stop(Another) end
end).

fresh_vm_recovery(_) ->
    [begin
        Args = ["+S", "2:2", "-noshell", "-pa"] ++ code:get_path() ++
            ["-s", "loom_outbox_pg_crash_fixture", "run", "-extra", Mode],
        Port = open_port({spawn_executable, os:find_executable("erl")},
            [binary, exit_status, stderr_to_stdout, {args, Args}]),
        ?assertMatch({0, _}, loom_host_test_fixture:child_result(Port, <<>>))
    end || Mode <- ["queue", "crash", "recover", "verify"]].
