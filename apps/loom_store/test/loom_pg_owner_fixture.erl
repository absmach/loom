%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% A persistent owner in an independent BEAM VM, controlled through peer stdio.
-module(loom_pg_owner_fixture).
-behaviour(gen_server).
-include("loom_store.hrl").
-export([start/2,info/0,write/0,init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3]).
start(Id,C)->gen_server:start({local,?MODULE},?MODULE,{Id,C},[]).
info()->gen_server:call(?MODULE,info).
write()->gen_server:call(?MODULE,write).
init({Id,C})->
    {ok,_}=application:ensure_all_started(loom_store),
    {ok,Pool}=loom_pg_pool:start(loom_pg_remote_pool,C),
    {ok,H}=loom_store_pg:open(Id,Pool),{ok,{H,Pool}}.
handle_call(info,_,S={{loom_store_pg,D},_})->{reply,maps:with([epoch,session,lock_id],D),S};
handle_call(write,_,S={H,_})->
    R=try loom_store:put(H,capacity_controls,#capacity_control{id=remote,data=#{persisted=>true}})
        catch error:{postgres,Reason}->{error,Reason} end,
    {reply,R,S}.
handle_cast(_,S)->{noreply,S}.
handle_info(_,S)->{noreply,S}.
terminate(_,{H,Pool})->loom_store_pg:close(H),loom_pg_pool:stop(Pool).
code_change(_,S,_)->{ok,S}.
