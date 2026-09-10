-module(loom_planner_adapter).

-callback plan(map(), map()) -> {ok, map()} | {error, term()}.
-callback clarify(map(), map()) -> {ok, map()} | {error, term()}.
-callback replan(map(), map()) -> {ok, map()} | {error, term()}.
-callback assess(map(), map()) -> {ok, map()} | {error, term()}.
-optional_callbacks([clarify/2, replan/2, assess/2]).
