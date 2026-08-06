-module(loom_runtime_backend).

-callback run(file:name_all(), [string()], map()) ->
    {ok, map()} | {error, map()}.
