%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Offline query endpoint; native immutable snapshots never start an owner.
-module(loom_pg_snapshot).
-export([new/2,list/2,instance/1,close/1]).
new(I,Rows)->loom_store_snapshot:new([{T,R}||{J,T,R}<-Rows,J=:=I]).
list(H,T)->loom_store:list(H,T).
%% Query facades read immutable options through this minimal child-spec endpoint.
%% It exposes no services and never starts a supervisor or engine owner.
instance(O)->spawn_link(fun()->loop(O) end).
loop(O)->receive
    {'$gen_call',From,{get_childspec,loom_instance_recovery}}->
        gen_server:reply(From,{ok,#{start=>{loom_services,start_child,[undefined,undefined,undefined,[undefined,O]]}}}),loop(O);
    {'$gen_call',From,_}->gen_server:reply(From,{error,offline_read_only}),loop(O);
    stop->ok
end.
close(P)->P!stop,ok.
