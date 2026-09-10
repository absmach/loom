-module(loom_cli_backend).

-callback submit(binary()) -> {ok, map()} | {error, term()}.
-callback status(binary()) -> {ok, map()} | {error, term()}.
-callback approve(binary(), binary()) -> ok | {ok, map()} | {error, term()}.
-callback projects() -> {ok, [map()]} | {error, term()}.
-callback context_requests(binary()) -> {ok, [map()]} | {error, term()}.
-callback answer(binary(), binary(), binary()) -> {ok, map()} | {error, term()}.
-callback intakes() -> {ok, [map()]} | {error, term()}.
-callback intake(binary()) -> {ok, map()} | {error, term()}.
-callback answer_intake(binary(), pos_integer(), binary(), binary()) -> {ok, map()} | {error, term()}.
-callback cancel_intake(binary(), binary()) -> {ok, map()} | {error, term()}.
-callback acceptance(binary()) -> {ok, map()} | {error, term()}.
-callback resolve_acceptance(binary(), pos_integer(), retry | abandon, binary()) -> {ok, map()} | {error, term()}.
-optional_callbacks([context_requests/1, answer/3, intakes/0, intake/1, answer_intake/4, cancel_intake/2,
                     acceptance/1, resolve_acceptance/4]).
