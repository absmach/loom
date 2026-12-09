%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Minimal cold host. No producer definitions, record headers or test assertions:
%% sending those terms over peer RPC before startup could mask missing atoms.
-module(loom_pg_fresh_fixture).
-behaviour(gen_server).
-export([start/2, call/3, info/0, probe/1, stored/2, init/1, handle_call/3, handle_cast/2,
    handle_info/2, terminate/2, execute/2, authorize/4]).

start(Config, Id) -> gen_server:start({local, ?MODULE}, ?MODULE, {Config, Id}, []).
call(Module, Function, Args) -> gen_server:call(?MODULE, {call, Module, Function, Args}, 30000).
info() -> gen_server:call(?MODULE, info).
stored(Mode, Key) -> gen_server:call(?MODULE, {stored, Mode, Key}).
probe(Name) -> try binary_to_existing_atom(Name, utf8), true catch error:badarg -> false end.

init({Config, Id}) ->
    process_flag(trap_exit, true),
    {ok, _} = application:ensure_all_started(loom_core),
    {ok, Pool} = loom_pg_pool:start(loom_pg_fresh_pool, Config),
    Calls = ets:new(calls, [public, set]), ets:insert(Calls, {calls, 0}),
    Entry = #{module => ?MODULE, options => #{calls => Calls}, effect => read_only},
    {ok, Instance} = loom_instance:start_link(#{id => Id, storage => {postgres, Pool},
        authorization => #{module => ?MODULE, options => #{}},
        operations => #{{<<"fixture.draft">>, <<"1">>} => Entry, {<<"fixture.review">>, <<"1">>} => Entry}}),
    ok = gen_server:call(loom_instance:service(Instance, loom_instance_recovery), ready, 10000),
    {ok, {Instance, Pool, Calls}}.
handle_call({call, Module, Function, Args}, _, S = {I, _, _}) ->
    Result = try apply(Module, Function, [I | Args]) catch Class:Reason:Stack -> {fixture_error, Class, Reason, Stack} end,
    {reply, Result, S};
handle_call({stored, Mode, Key}, _, S = {I, _, _}) ->
    Store = loom_services:store(loom_instance:options(I)),
    Result = try
        {ok, Record} = loom_store:get(Store, capacity_controls, Key),
        case Mode of digest -> crypto:hash(sha256, term_to_binary(element(3, Record), [deterministic]));
            read -> ok end
    catch error:{postgres, Reason} -> {error, Reason} end,
    {reply, Result, S};
handle_call(info, _, S = {I, _, Calls}) ->
    {loom_store_pg, D} = loom_services:store(loom_instance:options(I)),
    {reply, (maps:with([epoch, session], D))#{calls => ets:lookup_element(Calls, calls, 2)}, S}.
handle_cast(_, S) -> {noreply, S}.
handle_info(_, S) -> {noreply, S}.
terminate(_, {I, Pool, _}) -> gen_server:stop(I, shutdown, 10000), loom_pg_pool:stop(Pool).

authorize(_, _, _, _) -> allow.
execute(Envelope, #{calls := Calls}) ->
    ets:update_counter(Calls, calls, 1),
    Input = maps:get(<<"workflow">>, maps:get(input, Envelope)),
    case maps:get(<<"mode">>, Input, <<>>) of
        <<"wait">> -> receive finish -> ok end;
        _ -> ok
    end,
    (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id,
        operation_id, generation, input_digest], Envelope))#{outcome => completed,
        output => #{<<"text">> => <<"Persistent draft">>}}.
