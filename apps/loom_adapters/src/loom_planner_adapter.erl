-module(loom_planner_adapter).

-callback plan(map(), map()) -> {ok, map()} | {error, term()}.
