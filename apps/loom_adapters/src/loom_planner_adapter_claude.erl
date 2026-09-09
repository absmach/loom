-module(loom_planner_adapter_claude).

-behaviour(loom_planner_adapter).

-export([plan/2, build_prompt/1, default_args/1, schema/0, decode_output/1]).

plan(Objective, Options) when is_map(Objective), is_map(Options) ->
    Command = maps:get(command, Options, "claude"),
    Args = maps:get(args, Options, default_args(Objective)),
    Runtime = maps:get(runtime, Options, loom_runtime),
    RuntimeOptions = maps:get(runtime_options, Options, #{}),
    case Runtime:run(Command, Args, RuntimeOptions) of
        {ok, #{output := Output} = RuntimeResult} ->
            case decode_output(Output) of
                {ok, Graph} -> {ok, Graph#{runtime => RuntimeResult}};
                Error -> Error
            end;
        {error, RuntimeResult} ->
            {error, {planner_execution_failed, RuntimeResult}}
    end.

default_args(Objective) ->
    [
        "-p",
        build_prompt(Objective),
        "--output-format", "json",
        "--json-schema", schema(),
        "--tools", "",
        "--no-session-persistence"
    ].

build_prompt(Objective) ->
    Suggested = format_list(maps:get(suggested_decomposition, Objective, [])),
    Lines = [
        "Act as Loom's planner. Produce a dependency-aware coding task DAG for this objective.",
        "Do not execute code. Keep tasks independently executable and dependencies minimal.",
        "Use stable short task IDs. Every dependency must reference another returned task ID.",
        "Refine the suggested decomposition when present.",
        "",
        "Objective:\n" ++ to_list(maps:get(objective, Objective, <<>>)),
        "Constraints:\n" ++ format_list(maps:get(constraints, Objective, [])),
        "Non-goals:\n" ++ format_list(maps:get(non_goals, Objective, [])),
        "Project acceptance criteria:\n" ++ format_list(maps:get(acceptance_criteria, Objective, [])),
        "Suggested decomposition:\n" ++ Suggested
    ],
    string:join(Lines, "\n").

schema() ->
    binary_to_list(iolist_to_binary(json:encode(#{
        <<"type">> => <<"object">>,
        <<"required">> => [<<"tasks">>],
        <<"additionalProperties">> => false,
        <<"properties">> => #{
            <<"tasks">> => #{
                <<"type">> => <<"array">>,
                <<"minItems">> => 1,
                <<"items">> => #{
                    <<"type">> => <<"object">>,
                    <<"required">> => [<<"id">>, <<"title">>, <<"description">>, <<"acceptance_criteria">>, <<"dependencies">>],
                    <<"additionalProperties">> => false,
                    <<"properties">> => #{
                        <<"id">> => #{<<"type">> => <<"string">>},
                        <<"title">> => #{<<"type">> => <<"string">>},
                        <<"description">> => #{<<"type">> => <<"string">>},
                        <<"acceptance_criteria">> => #{<<"type">> => <<"array">>, <<"items">> => #{<<"type">> => <<"string">>}},
                        <<"dependencies">> => #{<<"type">> => <<"array">>, <<"items">> => #{<<"type">> => <<"string">>}},
                        <<"priority">> => #{<<"type">> => <<"string">>, <<"enum">> => [<<"critical">>, <<"high">>, <<"normal">>, <<"low">>]},
                        <<"expected_files">> => #{<<"type">> => <<"array">>, <<"items">> => #{<<"type">> => <<"string">>}}
                    }
                }
            }
        }
    }))).

decode_output(Output) ->
    Binary = unicode:characters_to_binary(Output),
    case decode_json(Binary) of
        {ok, Decoded} -> extract_graph(Decoded);
        {error, Reason} -> decode_json_lines(string:split(Binary, <<"\n">>, all), Reason)
    end.

decode_json_lines([], OriginalReason) ->
    {error, {invalid_planner_output, OriginalReason}};
decode_json_lines(Lines, OriginalReason) ->
    [Line | Rest] = lists:reverse(Lines),
    case decode_json(string:trim(Line)) of
        {ok, Decoded} -> extract_graph(Decoded);
        {error, _} -> decode_json_lines(lists:reverse(Rest), OriginalReason)
    end.

decode_json(Binary) ->
    try {ok, json:decode(Binary)}
    catch error:Reason -> {error, Reason}
    end.

extract_graph(#{<<"structured_output">> := Graph}) when is_map(Graph) ->
    {ok, Graph};
extract_graph(#{<<"result">> := Result}) when is_binary(Result) ->
    try {ok, json:decode(Result)}
    catch error:Reason -> {error, {invalid_planner_result, Reason}}
    end;
extract_graph(#{<<"tasks">> := _} = Graph) ->
    {ok, Graph};
extract_graph(_) ->
    {error, missing_structured_output}.

format_list([]) -> "- None";
format_list(Items) -> string:join(["- " ++ to_list(Item) || Item <- Items], "\n").

to_list(Value) when is_binary(Value) -> unicode:characters_to_list(Value);
to_list(Value) when is_atom(Value) -> atom_to_list(Value);
to_list(Value) when is_list(Value) -> Value.
