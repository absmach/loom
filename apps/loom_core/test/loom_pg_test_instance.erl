%% Temporary parity harness: existing explicit ETS fixtures can exercise the SQL
%% engine. Mnesia-specific crash/import/helper fixtures retain their own storage.
%% There is no test switch or implicit database selection in production code.
-module(loom_pg_test_instance).
-include_lib("loom_store/include/loom_store.hrl").
-export([start_link/1, put_execution/2, timeout/1, burst_command/1]).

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

start_link(#{storage := ets, id := Id} = Options) ->
    case persistent_term:get(?MODULE, undefined) of
        undefined -> loom_instance:start_link(Options);
        #{pool := Pool, count := Count} ->
            counters:add(Count, 1, 1),
            Unique = <<Id/binary, "-pg-", (integer_to_binary(erlang:unique_integer([positive, monotonic])))/binary>>,
            loom_instance:start_link(Options#{id => Unique, storage => {postgres, Pool}})
    end;
start_link(Options) -> loom_instance:start_link(Options).
