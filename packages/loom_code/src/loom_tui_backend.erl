-module(loom_tui_backend).

-callback overview() -> {ok, map()} | {error, term()}.
-callback status(binary()) -> {ok, map()} | {error, term()}.
-callback task(binary()) -> {ok, map()} | {error, term()}.
-callback approve(binary(), binary()) -> ok | {ok, map()} | {error, term()}.
-callback cancel(binary(), binary(), binary()) -> {ok, map()} | {error, term()}.
-callback resolve(binary(), retry | abandon, binary()) -> {ok, map()} | {error, term()}.
-callback resolve_acceptance(binary(), pos_integer(), retry | abandon, binary()) -> {ok, map()} | {error, term()}.
-optional_callbacks([resolve_acceptance/4]).
