%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Cross-store fencing handshake. Preparing a new fence does not activate it.
%% The product transaction installs/revokes its fence before attesting activation.
-module(loom_resource_lease).
-include_lib("loom_store/include/loom_store.hrl").
-export([request/4]).
-define(MAX, 9007199254740991).

request(Instance, Action, C, Cmd) ->
    case valid(Action, C, Cmd) of
        false -> err(invalid_request);
        true -> loom_api:command(fun() ->
            O = loom_instance:options(Instance), Store = loom_services:store(O),
            Scope = maps:get(scope, C), Key = {Scope, maps:get(resource_id, Cmd)},
            loom_store:authorized_transaction(Store,
                fun() ->
                    Lease = case loom_store:get(Store, resource_leases, Key) of
                        {ok, #resource_lease{data = D}} -> D;
                        _ -> #{fence => 0, state => vacant}
                    end,
                    Receipt = case Action of get -> none;
                        _ -> loom_store:get(Store, lease_commands, {Scope, maps:get(command_id, Cmd)}) end,
                    {Lease, Receipt}
                end,
                fun({Lease, Receipt}) ->
                    Evidence = case Receipt of
                        {ok, #lease_command{data = #{action := Action, command := Cmd, evidence := Saved}}} -> Saved;
                        _ -> Lease
                    end,
                    loom_authorization:check(O, policy(Action), C,
                        #{instance_id => maps:get(instance_id, O), scope => Scope,
                            resource_id => maps:get(resource_id, Cmd), lease => Evidence, command => Cmd})
                end,
                fun({Lease, Receipt}) -> commit(Action, Store, Key, Cmd, Lease, Receipt) end)
        end)
    end.

policy(get) -> lease_read;
policy(prepare) -> lease_prepare;
policy(activate) -> lease_activate;
policy(release) -> lease_release.

commit(get, _, _, _, Lease, _) -> {ok, project(Lease)};
commit(A, _, _, Cmd, _, {ok, #lease_command{data = #{action := A, command := Cmd, reply := Reply}}}) -> {ok, Reply};
commit(_, _, _, _, _, {ok, _}) -> err(idempotency_conflict);
commit(A, Store, {Scope, _} = Key, Cmd, Lease, _) ->
    Now = loom_clock:now_ms(),
    case transition(A, Cmd, Lease, Now) of
        {ok, Next} ->
            Reply = (project(Next))#{command_id => maps:get(command_id, Cmd)},
            ok = loom_store:put(Store, resource_leases, #resource_lease{id = Key, data = Next}),
            Receipt = #{action => A, command => Cmd, evidence => Lease, reply => Reply},
            ok = loom_store:put(Store, lease_commands,
                #lease_command{id = {Scope, maps:get(command_id, Cmd)}, data = Receipt}),
            {ok, Reply};
        Error -> Error
    end.

transition(prepare, #{expected_fence := Fence, holder_id := Holder, ttl_ms := TTL},
        #{fence := Fence}, Now) when Fence < ?MAX ->
    {ok, #{fence => Fence + 1, state => pending, holder_id => Holder,
        expires_at_unix_ms => Now + TTL}};
transition(activate, #{expected_fence := Fence, receipt_ref := Receipt},
        #{fence := Fence, state := pending, expires_at_unix_ms := Expires} = Lease, Now) when Now < Expires ->
    {ok, Lease#{state => active, activation_receipt => Receipt}};
transition(release, #{expected_fence := Fence, receipt_ref := Receipt},
        #{fence := Fence, state := State} = Lease, _) when State =:= active; State =:= pending ->
    {ok, Lease#{state => released, release_receipt => Receipt}};
transition(_, _, _, _) -> err(stale_lease).

project(Lease) ->
    Expires = maps:get(expires_at_unix_ms, Lease, 0),
    Active = maps:get(state, Lease) =:= active andalso loom_clock:now_ms() < Expires,
    (maps:with([fence, holder_id, state, expires_at_unix_ms], Lease))#{schema_version => 1,
        active => Active, receiver_enforcement_required => true}.

valid(A, C, Cmd) when is_map(C), is_map(Cmd) ->
    Fields = case A of get -> [resource_id];
        prepare -> [resource_id, command_id, expected_fence, holder_id, ttl_ms];
        activate -> [resource_id, command_id, expected_fence, receipt_ref];
        release -> [resource_id, command_id, expected_fence, receipt_ref]; _ -> [invalid] end,
    element(1, loom_protocol:validate(context, C)) =:= ok andalso
        lists:sort(maps:keys(Cmd)) =:= lists:sort(Fields) andalso
        lists:all(fun(K) -> id(maps:get(K, Cmd)) end, Fields -- [expected_fence, ttl_ms]) andalso
        (A =:= get orelse units(maps:get(expected_fence, Cmd))) andalso
        (A =/= prepare orelse (units(maps:get(ttl_ms, Cmd)) andalso maps:get(ttl_ms, Cmd) >= 1
            andalso maps:get(ttl_ms, Cmd) =< 300000));
valid(_, _, _) -> false.
units(N) -> is_integer(N) andalso N >= 0 andalso N =< ?MAX.
id(B) -> is_binary(B) andalso byte_size(B) > 0 andalso byte_size(B) =< 256 andalso unicode:characters_to_binary(B) =:= B.
err(Code) -> loom_workflow:error_result(Code).
