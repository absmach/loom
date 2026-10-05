%% Host policy resolves current authority; engine configuration never grants it.
-module(loom_authorization).
-export([check/4]).
-callback authorize(atom(), map(), map(), map()) -> allow | deny.

check(Options, Action, Context, Resource) ->
    %% A policy may log, meter or call a host service. Never replay it on a
    %% confirmed SQL rollback, including indirect calls from command helpers.
    case loom_pg_tx:active() of
        true -> error({postgres, authorization_inside_transaction});
        false -> ok
    end,
    case loom_recovery:check(Options,Action) of
        ok -> case loom_recovery:check_scope(Options,Action,Context) of
            ok->policy(Options,Action,Context,Resource); ScopeError->ScopeError end;
        Error -> Error
    end.

policy(Options, Action, Context, Resource) ->
    case maps:get(authorization, Options, undefined) of
        #{module := Module, options := PolicyOptions} ->
            try Module:authorize(Action, Context, Resource, PolicyOptions) of
                allow -> ok;
                _ -> {error, #{schema_version => 1, code => forbidden}}
            catch _:_ -> {error, #{schema_version => 1, code => forbidden}} end;
        _ -> {error, #{schema_version => 1, code => forbidden}}
    end.
