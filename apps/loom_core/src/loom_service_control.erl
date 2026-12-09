%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_service_control).
-include_lib("loom_store/include/loom_store.hrl").
-export([run/4,admit/2,ready/1,state/1]).
state(S)->case loom_store_lifecycle:get(S,#{},service,<<"admission">>) of
    none->#{schema_version=>1,revision=>0,state=>open};D->D end.
run(service_status,O,_,_)->
    S=loom_services:store(O),D=state(S),
    {ok,D#{held_attempts=>loom_store:held_count(S)}};
run(service_configure,O,_,Cmd)->
    S=loom_services:store(O),D=state(S),
    case maps:get(revision,D)=:=maps:get(expected_revision,Cmd) of
        false->loom_workflow:error_result(stale_revision);
        true->Next=D#{revision=>maps:get(revision,D)+1,state=>maps:get(state,Cmd)},
            loom_store_lifecycle:put(S,#{},service,<<"admission">>,Next),{ok,Next}
    end.
admit(S,P)->case {maps:get(state,state(S)),maps:is_key(orchestrated_parent,loom_workflow:metadata(P))} of
    {draining,false}->loom_workflow:error_result(service_draining);_->ok end.
ready(Instance)->
    try
        O=loom_instance:options(Instance),S=loom_services:store(O),
        loom_store:read_transaction(S,fun()->maps:get(state,state(S))=:=open end) andalso
            loom_recovery:check(O,execute)=:=ok
    catch _:_ ->false end.
