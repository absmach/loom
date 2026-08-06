-module(loom_worker_adapter).

-callback run(map(), map()) -> {ok, map()} | {error, map()}.
