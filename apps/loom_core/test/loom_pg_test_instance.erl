%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Explicit test adapter: ephemeral fixtures can also exercise SQL; durable
%% restart and restore fixtures always require the disposable PostgreSQL runner.
%% There is no test switch or implicit database selection in production code.
-module(loom_pg_test_instance).
-include_lib("loom_store/include/loom_store.hrl").
-export([start_link/1, put_execution/2, timeout/1, burst_command/1, with_postgres/1, vm_start/0, backup/1, restore/1, checkpoint/0]).

%% Existing memory-only fixtures sometimes inserted orphan attempts. Seed their
%% actual parent identities on every backend; SQL constraints stay unchanged.
put_execution(Store, E = #execution{project_id = Id, task_id = Task}) ->
    case loom_store:get(Store, projects, Id) of
        {error, not_found} -> ok = loom_store:put(Store, projects, #project{id = Id, status = completed});
        _ -> ok
    end,
    case Task of
        undefined -> ok;
        _ -> case loom_store:get(Store, tasks, Task) of
            {error, not_found} -> ok = loom_store:put(Store, tasks, #task{id = Task, project_id = Id});
            {ok, #task{project_id = Id}} -> ok
        end
    end,
    loom_store:put(Store, executions, E).

%% Burst correctness fixtures are not the fixed PG-6 performance gate. Keep
%% original memory-store waits; allow SQL round trips and durable JSON encoding.
timeout(N) -> case persistent_term:get(?MODULE, undefined) of undefined -> N; _ -> N * 8 end.
burst_command(C = #{definition := D = #{limits := Limits}}) ->
    case persistent_term:get(?MODULE, undefined) of
        undefined -> C;
        _ -> C#{definition => D#{limits => Limits#{max_duration_ms => 180000}}}
    end.

%% Returns once the instance's start recovery has run, as commands wait for it
%% (loom_instance_recovery `ready`). Fixtures that write runs straight to the
%% store otherwise race it: on PostgreSQL it can still be scanning, and takes a
%% run written meanwhile for one left by a restart.
start_link(Options) -> recovered(start(Options)).

recovered({ok, I} = Started) ->
    ok = gen_server:call(loom_instance:service(I, loom_instance_recovery), ready, 30000),
    Started;
recovered(Other) -> Other.

start(#{storage := ets, id := Id} = Options) ->
    case persistent_term:get(?MODULE, undefined) of
        undefined -> loom_instance:start_link(Options);
        #{pool := Pool, count := Count} ->
            counters:add(Count, 1, 1),
            Unique = <<Id/binary, "-pg-", (integer_to_binary(erlang:unique_integer([positive, monotonic])))/binary>>,
            loom_instance:start_link(Options#{id => Unique, storage => {postgres, Pool}})
    end;
start(#{storage := postgres_test} = Options) ->
    #{pool := Pool} = persistent_term:get(?MODULE),
    Id = maps:get(id, Options), Suffix = get(loom_pg_test_namespace),
    Scoped = case binary:match(Id, Suffix) of
        nomatch -> <<Id/binary, Suffix/binary>>;
        _ -> Id
    end,
    loom_instance:start_link(Options#{id => Scoped, storage => {postgres, Pool}});
start(Options) -> loom_instance:start_link(Options).

with_postgres(Fun) ->
    case persistent_term:get(?MODULE, undefined) of
        #{pool := _} -> ok;
        undefined -> error({postgres_fixture_required, "scripts/check_postgres_engine.py"})
    end,
    put(loom_pg_test_namespace, <<"-durable-", (integer_to_binary(erlang:unique_integer([positive, monotonic])))/binary>>),
    try Fun() after erase(loom_pg_test_namespace) end.
checkpoint() -> ok.
vm_start() ->
    [Dir, _] = init:get_plain_arguments(),
    put(loom_pg_test_namespace, <<"-vm-", (integer_to_binary(erlang:phash2(Dir)))/binary>>),
    {ok, _} = application:ensure_all_started(loom_core),
    C = #{host => <<"127.0.0.1">>, port => list_to_integer(os:getenv("LOOM_PG_TEST_PORT")),
        database => <<"loom_pg3">>, username => <<"loom_runtime">>,
        password => list_to_binary(os:getenv("LOOM_PG_TEST_RUNTIME_PASSWORD")), tls => local},
    {ok, Pool} = loom_pg_pool:start(loom_pg_vm_test_pool, C),
    persistent_term:put(?MODULE, #{pool => Pool, count => counters:new(1, [atomics])}), ok.
backup(Path) -> snapshot("backup", Path).
restore(Path) -> snapshot("restore", Path).
snapshot(Mode, Path) ->
    Port = open_port({spawn_executable, os:find_executable("python3")},
        [binary, exit_status, stderr_to_stdout,
         {args, ["scripts/postgres_native_snapshot.py", Mode, Path]}]),
    case loom_host_test_fixture:child_result(Port, <<>>) of
        {0, _} -> ok;
        Error -> error({snapshot_failed, Error})
    end.
