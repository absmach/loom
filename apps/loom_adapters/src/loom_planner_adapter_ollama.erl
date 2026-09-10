-module(loom_planner_adapter_ollama).
-behaviour(loom_planner_adapter).
-export([plan/2]).

plan(Objective, Options) ->
    case maps:get(mcp, Options, false) of
        false -> generate(Objective, Options);
        _ -> {error, unsupported_planning_mcp_configuration}
    end.

generate(Objective, Options) ->
    case loom_ollama:generate(loom_planner_adapter_claude:build_prompt(Objective),
            loom_planner_adapter_claude:schema(), Options) of
        {ok, Content, Metadata} ->
            case loom_planner_adapter_claude:decode_output(Content) of
                {ok, Graph} -> {ok, Graph#{runtime => Metadata}};
                Error -> Error
            end;
        Error -> Error
    end.
