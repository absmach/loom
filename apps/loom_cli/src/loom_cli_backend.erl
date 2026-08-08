-module(loom_cli_backend).

-callback submit(binary()) -> {ok, map()} | {error, term()}.
-callback status(binary()) -> {ok, map()} | {error, term()}.
-callback approve(binary(), binary()) -> ok | {ok, map()} | {error, term()}.
-callback projects() -> {ok, [map()]} | {error, term()}.
-callback overview() -> {ok, map()} | {error, term()}.
-callback task(binary()) -> {ok, map()} | {error, term()}.
-callback cancel(binary(), binary(), binary()) -> {ok, map()} | {error, term()}.
-callback resolve(binary(), retry | abandon, binary()) -> {ok, map()} | {error, term()}.
