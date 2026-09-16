%% Host policy resolves current authority; engine configuration never grants it.
-module(loom_authorization).
-export([check/4]).
-callback authorize(atom(), map(), map(), map()) -> allow | deny.

check(Options, Action, Context, Resource) ->
    case maps:get(authorization, Options, undefined) of
        #{module := Module, options := PolicyOptions} ->
            try Module:authorize(Action, Context, Resource, PolicyOptions) of
                allow -> ok;
                _ -> {error, #{schema_version => 1, code => forbidden}}
            catch _:_ -> {error, #{schema_version => 1, code => forbidden}} end;
        _ -> {error, #{schema_version => 1, code => forbidden}}
    end.
