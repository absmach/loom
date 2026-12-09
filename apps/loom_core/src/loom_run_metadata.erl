%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Mutable run metadata: a small JSON object on a run that its steps and the
%% application update while it runs (progress, the current phase, counters for a
%% UI) and that clients read with the run. It is state, not history: the last
%% write wins and nothing is journaled, so a step that runs again writes again.
%%
%% Updates are lists of operations applied in order, atomically: `set` a key to a
%% JSON value, or `delete` a key. A run holds at most 64 keys of at most 128 bytes
%% and 64 KiB of JSON in all; a finished run refuses updates.
-module(loom_run_metadata).
-include_lib("loom_store/include/loom_store.hrl").
-export([callback/2, update/3, apply_ops/3, get/2]).

-define(MAX_KEYS, 64).
-define(MAX_KEY, 128).
-define(MAX_BYTES, 65536).
-define(MAX_OPS, 32).

%% Closure injected into every embedded operation's options.
callback(Options, #{workflow_id := W}) -> fun(Ops) -> apply_ops(Options, W, Ops) end.

%% The application's update: needs `signal` authority on the run.
update(Instance, Context, Command) ->
    loom_api:command(fun() ->
        case loom_protocol:validate(context, Context) of
            {ok, _} ->
                Options = loom_instance:options(Instance),
                case Command of
                    #{workflow_id := W, updates := Ops} when is_binary(W) ->
                        case loom_workflow:lookup(Options, Context, W) of
                            {ok, _} ->
                                case loom_authorization:check(Options, signal, Context, #{workflow_id => W}) of
                                    ok -> apply_ops(Options, W, Ops);
                                    Error -> Error
                                end;
                            Error -> Error
                        end;
                    _ -> err(invalid_request)
                end;
            Error -> Error
        end
    end).

apply_ops(Options, W, Ops) ->
    case ops(Ops) of
        {ok, Valid} ->
            Store = loom_services:store(Options),
            loom_store:transaction(Store, fun() ->
                case loom_store:get(Store, projects, W) of
                    {ok, #project{status = S}} ->
                        case loom_workflow:terminal(S) of
                            true -> err(workflow_not_active);
                            false ->
                                Next = lists:foldl(fun
                                    ({set, K, V}, M) -> M#{K => V};
                                    ({delete, K}, M) -> maps:remove(K, M)
                                end, stored(Store, W), Valid),
                                case map_size(Next) =< ?MAX_KEYS andalso
                                        iolist_size(json:encode(Next)) =< ?MAX_BYTES of
                                    true ->
                                        ok = loom_store:put(Store, capacity_controls, #capacity_control{
                                            id = {run_metadata, W}, data = #{version => 1, metadata => Next}}),
                                        {ok, #{schema_version => 1, workflow_id => W, metadata => Next}};
                                    false -> err(metadata_limit_reached)
                                end
                        end;
                    _ -> err(not_found)
                end
            end);
        error -> err(invalid_request)
    end.

%% The run's metadata (an empty object when nothing was set).
get(Options, W) -> stored(loom_services:store(Options), W).

stored(Store, W) ->
    case loom_store:get(Store, capacity_controls, {run_metadata, W}) of
        {ok, #capacity_control{data = #{metadata := M}}} -> M;
        _ -> #{}
    end.

ops(Ops) when is_list(Ops), length(Ops) >= 1, length(Ops) =< ?MAX_OPS ->
    Valid = [op(O) || O <- Ops],
    case lists:member(error, Valid) of true -> error; false -> {ok, Valid} end;
ops(_) -> error.

op(#{op := Op} = O) -> op(Op, maps:get(key, O, undefined), maps:find(value, O));
op(#{<<"op">> := Op} = O) -> op(Op, maps:get(<<"key">>, O, undefined), maps:find(<<"value">>, O));
op(_) -> error.

op(Op, K, Value) when is_binary(K), byte_size(K) >= 1, byte_size(K) =< ?MAX_KEY ->
    case {Op, Value, unicode:characters_to_binary(K, utf8, utf8) =:= K} of
        {_, _, false} -> error;
        {S, {ok, V}, true} when S =:= set; S =:= <<"set">> -> {set, K, V};
        {D, error, true} when D =:= delete; D =:= <<"delete">> -> {delete, K};
        _ -> error
    end;
op(_, _, _) -> error.

err(Code) -> loom_workflow:error_result(Code).
