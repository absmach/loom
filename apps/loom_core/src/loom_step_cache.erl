%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Cross-run result cache: a step or a journaled call whose input matches one
%% recorded by an earlier run (in the same scope, within its TTL) gets that
%% result back without running.
%%
%% Only `read_only` and `billable` work can be cached: skipping it changes nothing
%% but cost. Mutations always run. Entries are keyed by the exact scope, a
%% namespace and the digest of the input, so one tenant never sees another's
%% results and different calls never share one:
%%
%%   * a journaled call (`cache: #{ttl_ms, name}` on journal_begin) uses the
%%     namespace `call:<name>`, by default `call:<operation>@<version>`;
%%   * an operation step (`cache: #{ttl_ms, key, name}` in the definition) uses
%%     `step:<operation>@<version>`, plus `/<name>`, over the digest of its input
%%     (run input, step input and dependency outputs), or of the values at `key`
%%     paths in it when given.
%%
%% Each namespace keeps at most 1,024 live entries; storing one more drops the
%% oldest, and expired entries are dropped when the namespace is next written.
-module(loom_step_cache).
-include_lib("loom_store/include/loom_store.hrl").
-export([request/1, lookup/4, store/7, cacheable/1, step_policy/1, step_digest/2, step_namespace/2,
    call_namespace/2, check_definition/2, clear/3]).

-define(MAX_ENTRIES, 1024).
-define(MAX_TTL_MS, 2592000000).

%% A journal_begin `cache` value (atom or binary keys): #{ttl_ms, name}, or error.
request(C) when is_map(C) ->
    Get = fun(K) -> maps:get(K, C, maps:get(atom_to_binary(K), C, undefined)) end,
    Known = lists:all(fun(K) -> lists:member(K, [ttl_ms, name, <<"ttl_ms">>, <<"name">>]) end, maps:keys(C)),
    case {Known, Get(ttl_ms), Get(name)} of
        {true, T, N} when is_integer(T), T >= 1000, T =< ?MAX_TTL_MS ->
            case N of
                undefined -> {ok, #{ttl_ms => T}};
                null -> {ok, #{ttl_ms => T}};
                _ -> case id(N) of true -> {ok, #{ttl_ms => T, name => N}}; false -> error end
            end;
        _ -> error
    end;
request(_) -> error.

cacheable(read_only) -> true;
cacheable(billable) -> true;
cacheable(_) -> false.

call_namespace(#{operation := Op, operation_version := V}, Cache) ->
    <<"call:", (maps:get(name, Cache, <<Op/binary, "@", V/binary>>))/binary>>.

step_namespace(#{operation := Op, operation_version := V}, Policy) ->
    Base = <<"step:", Op/binary, "@", V/binary>>,
    case maps:find(name, Policy) of
        {ok, Name} -> <<Base/binary, "/", Name/binary>>;
        error -> Base
    end.

%% The step's declared cache policy, or none.
step_policy(Step) -> maps:get(cache, Step, none).

%% The digest of a step's input, or of the values at its policy's key paths.
step_digest(Policy, Input) ->
    Value = case maps:find(key, Policy) of
        {ok, Paths} -> [lookup_path(P, Input) || P <- Paths];
        error -> Input
    end,
    {ok, Digest} = loom_protocol:digest(payload, #{schema_version => 1, value => Value}),
    Digest.

lookup_path([], V) -> V;
lookup_path([K | Rest], V) when is_map(V) ->
    case maps:find(K, V) of {ok, Next} -> lookup_path(Rest, Next); error -> null end;
lookup_path(_, _) -> null.

%% {hit, Value, Source} or miss; inside or outside a transaction.
lookup(Store, Scope, Namespace, Digest) ->
    case loom_store:get(Store, capacity_controls, {step_cache, Scope, Namespace, Digest}) of
        {ok, #capacity_control{data = #{value := V, expires_at_unix_ms := X} = D}} ->
            case X > loom_clock:now_ms() of
                true -> {hit, V, maps:get(source, D)};
                false -> miss
            end;
        _ -> miss
    end.

%% Record a result, inside the caller's transaction.
store(Store, Scope, Namespace, Digest, Value, TtlMs, Source) ->
    Now = loom_clock:now_ms(),
    IndexKey = {step_cache_index, Scope, Namespace},
    Entries = case loom_store:get(Store, capacity_controls, IndexKey) of
        {ok, #capacity_control{data = #{entries := E}}} -> E;
        _ -> []
    end,
    {Live, Stale} = lists:partition(fun({D, X}) -> X > Now andalso D =/= Digest end, Entries),
    {Dropped, Kept} = case length(Live) >= ?MAX_ENTRIES of
        true -> lists:split(length(Live) - ?MAX_ENTRIES + 1, Live);
        false -> {[], Live}
    end,
    [ok = loom_store:delete(Store, capacity_controls, {step_cache, Scope, Namespace, D})
        || {D, _} <- Stale ++ Dropped, D =/= Digest],
    Expires = Now + TtlMs,
    ok = loom_store:put(Store, capacity_controls, #capacity_control{id = {step_cache, Scope, Namespace, Digest},
        data = #{value => Value, stored_at_unix_ms => Now, expires_at_unix_ms => Expires, source => Source}}),
    ok = loom_store:put(Store, capacity_controls, #capacity_control{id = IndexKey,
        data = #{entries => Kept ++ [{Digest, Expires}]}}),
    ok.

%% Submission-time check: a cached step's operation must be read_only or billable.
check_definition(Definition, Options) ->
    Registry = loom_operations:all(Options),
    case problems(Definition, Registry) of
        [] -> ok;
        [{Path, Reason} | _] -> {error, #{schema_version => 1, code => invalid_input, path => Path, reason => Reason}}
    end.

problems(Definition, Registry) ->
    Steps = maps:get(steps, Definition, []),
    Own = [{[steps, Id, cache], cache_requires_read_only_or_billable}
        || #{id := Id, kind := operation, cache := _, operation := N, operation_version := V} <- Steps,
           not cacheable(maps:get(effect, maps:get({N, V}, Registry, #{}), undefined))],
    Own ++ lists:append(
        [problems(D, Registry) || #{kind := Kind, definition := D} <- Steps, Kind =:= child orelse Kind =:= map] ++
        [problems(D, Registry) || #{spawn := #{definitions := Defs}} <- Steps, #{definition := D} <- Defs] ++
        [problems(H, Registry) || {ok, H} <- [maps:find(on_failure, Definition)]]).

%% Drop every entry of the caller's scope in `namespace` (`manage_step_cache`).
clear(Instance, Context, #{namespace := Namespace}) ->
    case {loom_protocol:validate(context, Context), id(Namespace)} of
        {{ok, _}, true} ->
            loom_api:command(fun() ->
                Options = loom_instance:options(Instance),
                case loom_authorization:check(Options, manage_step_cache, Context, #{namespace => Namespace}) of
                    ok ->
                        Store = loom_services:store(Options), Scope = maps:get(scope, Context),
                        IndexKey = {step_cache_index, Scope, Namespace},
                        Count = loom_store:transaction(Store, fun() ->
                            Entries = case loom_store:get(Store, capacity_controls, IndexKey) of
                                {ok, #capacity_control{data = #{entries := E}}} -> E;
                                _ -> []
                            end,
                            [ok = loom_store:delete(Store, capacity_controls, {step_cache, Scope, Namespace, D})
                                || {D, _} <- Entries],
                            ok = loom_store:delete(Store, capacity_controls, IndexKey),
                            length(Entries)
                        end),
                        {ok, #{schema_version => 1, namespace => Namespace, cleared => Count}};
                    Error -> Error
                end
            end);
        {{error, _} = E, _} -> E;
        _ -> loom_workflow:error_result(invalid_request)
    end;
clear(_, _, _) -> loom_workflow:error_result(invalid_request).

id(B) -> is_binary(B) andalso byte_size(B) > 0 andalso byte_size(B) =< 256
    andalso unicode:characters_to_binary(B, utf8, utf8) =:= B.
