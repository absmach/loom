%% Test-only observer. Starts the configured application and snapshots its public API.
-module(loom_live_observer).
-export([run/0]).

run() ->
    ok = application:load(loom_code),
    %% Capture the worker's stream before completion, independently of ETS snapshots.
    {ok, Planner} = application:get_env(loom_code, planner),
    Project = maps:get(project_options, Planner),
    Worker = maps:get(worker_options, Project),
    LogPath = filename:join(filename:dirname(os:getenv("LOOM_LIVE_SNAPSHOT")), "worker.log"),
    Log = fun(Data) -> file:write_file(LogPath, Data, [append]) end,
    RuntimeOptions = maps:get(runtime_options, Worker, #{}),
    AdapterOptions = maps:get(adapter_options, Planner, #{}),
    PlannerRuntime = maps:get(runtime_options, AdapterOptions, #{}),
    PlannerLogPath = filename:join(filename:dirname(LogPath), "planner.log"),
    PlannerLog = fun(Data) -> file:write_file(PlannerLogPath, Data, [append]) end,
    application:set_env(loom_code, planner, Planner#{adapter_options => AdapterOptions#{
        runtime_options => PlannerRuntime#{log_fun => PlannerLog}}, project_options => Project#{
        worker_options => Worker#{runtime_options => RuntimeOptions#{log_fun => Log}}
    }}),
    {ok, _} = application:ensure_all_started(loom_code),
    loop(os:getenv("LOOM_LIVE_SNAPSHOT")).

loop(Path) ->
    {ok, Projects} = loom_code_api:projects(),
    Statuses = [begin {ok, S} = loom_code_api:status(maps:get(id, P)), S end || P <- Projects],
    Snapshot = #{projects => Statuses, notifications => loom_notification_service:status()},
    ok = file:write_file(Path ++ ".new", json:encode(json_safe(Snapshot))),
    ok = file:rename(Path ++ ".new", Path),
    timer:sleep(1000),
    loop(Path).

json_safe(M) when is_map(M) -> maps:map(fun(_, V) -> json_safe(V) end, M);
json_safe(L) when is_list(L) -> [json_safe(V) || V <- L];
json_safe(V) when is_tuple(V); is_pid(V); is_reference(V); is_function(V) ->
    iolist_to_binary(io_lib:format("~tp", [V]));
json_safe(V) -> V.
