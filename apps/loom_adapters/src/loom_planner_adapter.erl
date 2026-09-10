-module(loom_planner_adapter).

-callback plan(map(), map()) -> {ok, map()} | {error, term()}.
-callback clarify(map(), map()) -> {ok, map()} | {error, term()}.
-optional_callbacks([clarify/2]).
