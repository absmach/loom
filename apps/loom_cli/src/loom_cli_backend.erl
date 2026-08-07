-module(loom_cli_backend).

-callback submit(binary()) -> {ok, map()} | {error, term()}.
-callback status(binary()) -> {ok, map()} | {error, term()}.
-callback approve(binary(), binary()) -> ok | {ok, map()} | {error, term()}.
-callback projects() -> {ok, [map()]} | {error, term()}.
