-module(loom_review_adapter_claude).

-behaviour(loom_review_adapter).

-export([review/2, build_prompt/1, default_args/1, schema/0, decode_output/1]).

review(Package, Options) when is_map(Package), is_map(Options) ->
    Command = maps:get(command, Options, "claude"),
    Args = maps:get(args, Options, default_args(Package)),
    Runtime = maps:get(runtime, Options, loom_runtime),
    RuntimeOptions0 = maps:get(runtime_options, Options, #{}),
    RuntimeOptions = maybe_cwd(Package, RuntimeOptions0),
    case Runtime:run(Command, Args, RuntimeOptions) of
        {ok, #{output := Output} = RuntimeResult} ->
            case decode_output(Output) of
                {ok, Review} -> {ok, Review#{runtime => RuntimeResult}};
                Error -> Error
            end;
        {error, RuntimeResult} ->
            {error, {review_execution_failed, RuntimeResult}}
    end.

default_args(Package) ->
    [
        "-p", build_prompt(Package),
        "--output-format", "json",
        "--json-schema", schema(),
        "--tools", "",
        "--no-session-persistence"
    ].

build_prompt(Package) ->
    Lines = [
        "Act as Loom's independent code reviewer. Review only; do not edit files or execute code.",
        "Return accept only when the implementation satisfies all acceptance criteria and has no blocking defect.",
        "Return revision_required for fixable issues and reject only when the approach is fundamentally unsuitable.",
        "",
        section("Task", maps:get(title, Package, <<>>)),
        section("Description", maps:get(description, Package, <<>>)),
        section("Acceptance criteria", format_list(maps:get(acceptance_criteria, Package, []))),
        section("Validation result", io_lib:format("~tp", [maps:get(validation, Package, #{})])),
        section("Commits", format_list(maps:get(commits, Package, []))),
        section("Diff", maps:get(diff, Package, <<>>))
    ],
    unicode:characters_to_list(iolist_to_binary(lists:join("\n", Lines))).

schema() ->
    binary_to_list(iolist_to_binary(json:encode(#{
        <<"type">> => <<"object">>,
        <<"required">> => [<<"verdict">>, <<"feedback">>, <<"findings">>],
        <<"additionalProperties">> => false,
        <<"properties">> => #{
            <<"verdict">> => #{
                <<"type">> => <<"string">>,
                <<"enum">> => [<<"accept">>, <<"reject">>, <<"revision_required">>]
            },
            <<"feedback">> => #{<<"type">> => <<"string">>},
            <<"findings">> => #{<<"type">> => <<"array">>, <<"items">> => #{<<"type">> => <<"string">>}}
        }
    }))).

decode_output(Output) ->
    Binary = unicode:characters_to_binary(Output),
    case decode_json(Binary) of
        {ok, Decoded} -> extract_review(Decoded);
        {error, Reason} -> decode_json_lines(string:split(Binary, <<"\n">>, all), Reason)
    end.

decode_json_lines([], OriginalReason) ->
    {error, {invalid_review_output, OriginalReason}};
decode_json_lines(Lines, OriginalReason) ->
    [Line | Rest] = lists:reverse(Lines),
    case decode_json(string:trim(Line)) of
        {ok, Decoded} -> extract_review(Decoded);
        {error, _} -> decode_json_lines(lists:reverse(Rest), OriginalReason)
    end.

decode_json(Binary) ->
    try {ok, json:decode(Binary)}
    catch error:Reason -> {error, Reason}
    end.

extract_review(#{<<"structured_output">> := Review}) when is_map(Review) -> {ok, Review};
extract_review(#{<<"result">> := Result}) when is_binary(Result) ->
    try {ok, json:decode(Result)}
    catch error:Reason -> {error, {invalid_review_result, Reason}}
    end;
extract_review(#{<<"verdict">> := _} = Review) -> {ok, Review};
extract_review(_) -> {error, missing_structured_output}.

maybe_cwd(#{worktree := Worktree}, Options) when Worktree =/= undefined -> Options#{cwd => Worktree};
maybe_cwd(_, Options) -> Options.

section(Name, Value) -> [Name, ":\n", to_binary(Value)].

format_list([]) -> <<"- None">>;
format_list(Items) -> iolist_to_binary(lists:join("\n", [["- ", to_binary(Item)] || Item <- Items])).

to_binary(Value) when is_binary(Value) -> Value;
to_binary(Value) when is_list(Value) -> unicode:characters_to_binary(Value);
to_binary(Value) when is_atom(Value) -> atom_to_binary(Value);
to_binary(Value) -> iolist_to_binary(io_lib:format("~tp", [Value])).
