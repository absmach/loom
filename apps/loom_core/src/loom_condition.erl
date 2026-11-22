%% Declarative step conditions. A condition compares one direct dependency's
%% retained output at a key path with a JSON value; it never calls host code.
%% A dependency that was itself skipped has no output, so every path is missing:
%% `equals` is then false and `not_equals` is true.
-module(loom_condition).
-include_lib("loom_store/include/loom_store.hrl").
-export([evaluate/3, matches/2, lookup/2]).

evaluate(P, Step, Options) ->
    case maps:find(run_if, Step) of
        error -> run;
        {ok, Condition} ->
            W = loom_workflow:metadata(P),
            TaskId = maps:get(maps:get(step, Condition), maps:get(task_ids, W)),
            Output = case loom_store:get(loom_services:store(Options), tasks, TaskId) of
                {ok, T = #task{status = completed}} -> loom_workflow:output(T);
                _ -> missing
            end,
            case matches(Condition, Output) of
                true -> run;
                false -> {skip, Condition}
            end
    end.

matches(#{path := Path} = Condition, Output) ->
    Value = lookup(Path, Output),
    case Condition of
        #{equals := Expected} -> Value =/= missing andalso Value =:= Expected;
        #{not_equals := Expected} -> Value =:= missing orelse Value =/= Expected
    end.

lookup(_, missing) -> missing;
lookup([], Value) -> Value;
lookup([Key | Rest], Map) when is_map(Map) ->
    case maps:find(Key, Map) of
        {ok, Value} -> lookup(Rest, Value);
        error -> missing
    end;
lookup(_, _) -> missing.
