-module(loom_review_adapter_ollama).
-behaviour(loom_review_adapter).
-export([review/2]).

review(Package, Options) ->
    case loom_ollama:generate(loom_review_adapter_claude:build_prompt(Package),
            loom_review_adapter_claude:schema(), Options) of
        {ok, Content, Metadata} ->
            case loom_review_adapter_claude:decode_output(Content) of
                {ok, Review} -> {ok, Review#{runtime => Metadata}};
                Error -> Error
            end;
        Error -> Error
    end.
