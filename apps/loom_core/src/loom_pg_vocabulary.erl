%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% The codec only accepts existing atoms. A cold VM must load the shipped native
%% vocabulary before reading retained state, not rely on prior command execution.
%% The catalogue comes from trusted application metadata, never database values
%% or the host operation registry. Loading it invokes no host policy/adapter.
-module(loom_pg_vocabulary).
-export([prepare/0]).

prepare() ->
    case loom_pg_tx:active() of
        true -> error({postgres, incompatible_transaction});
        false -> prepare_apps([loom_store, loom_core])
    end.

prepare_apps([]) -> ok;
prepare_apps([App | Rest]) ->
    case application:load(App) of
        ok -> load_modules(App, Rest);
        {error, {already_loaded, App}} -> load_modules(App, Rest);
        _ -> {error, runtime_vocabulary_unavailable}
    end.

load_modules(App, Rest) ->
    case application:get_key(App, modules) of
        {ok, [_ | _] = Modules} ->
            case code:ensure_modules_loaded(Modules) of
                ok -> prepare_apps(Rest);
                {error, _} -> {error, runtime_vocabulary_unavailable}
            end;
        _ -> {error, runtime_vocabulary_unavailable}
    end.
