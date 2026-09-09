-module(loom_cli_backend).

-callback submit(binary()) -> {ok, map()} | {error, term()}.
-callback status(binary()) -> {ok, map()} | {error, term()}.
-callback approve(binary(), binary()) -> ok | {ok, map()} | {error, term()}.
-callback projects() -> {ok, [map()]} | {error, term()}.
-callback context_requests(binary()) -> {ok, [map()]} | {error, term()}.
-callback answer(binary(), binary(), binary()) -> {ok, map()} | {error, term()}.
-optional_callbacks([context_requests/1, answer/3]).
