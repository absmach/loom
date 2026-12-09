%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Durable remote admission. All claim decisions execute under the store writer lock.
-module(loom_pool).
-include_lib("loom_store/include/loom_store.hrl").
-export([request/4, claim/2, mark/2, held/1, name/1, pending/1]).

request(Instance, Action, C, Cmd) ->
    case valid(Action,C,Cmd) of
        false -> err(invalid_request);
        true -> loom_api:command(fun() ->
            O=loom_instance:options(Instance), S=loom_services:store(O), N=maps:get(pool,Cmd),
            Key={pool,N}, ReceiptKey={pool_command,maps:get(scope,C),maps:get(command_id,Cmd,<<>>)},
            loom_store:authorized_transaction(S,
                fun()->{get(S,Key),get(S,ReceiptKey)} end,
                fun({Config,_})->loom_authorization:check(O,case Action of configure->manage_pool;_->observe_pool end,C,
                    #{pool=>N,configuration=>Config,command=>Cmd}) end,
                fun({Config,Receipt})->case Action of
                    get -> case Config of none->err(not_found);_-> {ok,Config#{usage=>usage(S,N)}} end;
                    configure -> configure(S,Key,ReceiptKey,C,Cmd,Config,Receipt)
                end end)
        end)
    end.
configure(_,_,_,C,Cmd,_,#{command:=Cmd,actor:=Actor,reply:=Reply}) ->
    case maps:get(id,maps:get(actor,C))=:=Actor of true->{ok,Reply};false->err(idempotency_conflict) end;
configure(_,_,_,_,_,_,R) when R=/=none -> err(idempotency_conflict);
configure(S,K,RK,C,Cmd,Old,none) ->
    Revision=case Old of none->0;_->maps:get(revision,Old) end,
    case maps:get(expected_revision,Cmd)=:=Revision of
        false->err(stale_revision);
        true->
            Config=(maps:without([command_id,expected_revision],Cmd))#{schema_version=>1,revision=>Revision+1},
            put(S,K,Config),
            put(S,RK,#{command=>Cmd,actor=>maps:get(id,maps:get(actor,C)),reply=>Config}),
            {ok,Config}
    end.

mark(#{pool:=N},R)->R#{pool=>N};
mark(_,R)->R.
name(E)->loom_store_accounting:pool_name(E).
pending(E)->loom_store_accounting:pool_pending(E).
held(E)->loom_store_accounting:pool_held(E).

claim(O,E) ->
    case name(E) of null->ok;N->
        S=loom_services:store(O),
        case get(S,{pool,N}) of
            none->err(pool_waiting);
            Config->
                case loom_store:pool_attempts(S,N,1024) of
                    {error,_}->err(pool_waiting);
                    {ok,Rows}->choose(S,E,Config,Rows)
                end
        end
    end.
choose(S,E,C,Rows)->
    N=maps:get(pool,C), Key={pool_state,N},
    State=case get(S,Key) of none->#{credits=>#{},window=>0,admissions=>#{}};V->V end,
    Now=loom_clock:now_ms(),
    WindowMs=maps:get(window_ms,C),
    %% A backwards wall-clock adjustment must not replenish a used window.
    Window=max((Now div WindowMs)*WindowMs,maps:get(window,State)),
    Counts=case maps:get(window,State)=:=Window of true->maps:get(admissions,State);false->#{} end,
    Accounts=maps:get(accounts,C), Held=[X || X<-Rows,held(X)],
    PendingIds=maps:from_list([{X#execution.id,true} || X<-Rows,pending(X)]),
    Ready0=maps:filter(fun(Id,Until)->Until>Now andalso maps:is_key(Id,PendingIds) end,maps:get(ready,State,#{})),
    Ready=Ready0#{E#execution.id=>Now+5000},
    State1=State#{ready=>Ready},
    put(S,Key,State1),
    Candidates=[X || X<-Rows,pending(X),maps:is_key(X#execution.id,Ready),live(S,X,Now)],
    Eligible=[A || A<-Accounts,eligible(A,C,Held,Counts),lists:any(fun(X)->account(X)=:=key(A) end,Candidates)],
    Own=account(E),
    case length(Held)<maps:get(limit,C) andalso Eligible=/=[] of
        false->err(pool_waiting);
        true->
            OldCredits=maps:get(credits,State),
            Credits=maps:from_list([{key(A),maps:get(key(A),OldCredits,0)+maps:get(weight,A)} || A<-Eligible]),
            %% Stable tie-breaking independent of which worker wins the network race.
            [{_,Winner}|_]=lists:sort([{ -maps:get(key(A),Credits),key(A)} || A<-Eligible]),
            %% Within the winning account, higher submission priority goes first.
            {_,First}=hd(lists:sort([{-loom_remote:rank(X),X#execution.id} || X<-Candidates,account(X)=:=Winner])),
            case Own=:=Winner andalso E#execution.id=:=First of
                false->err(pool_waiting);
                true->
                    Total=lists:sum([maps:get(weight,A) || A<-Eligible]),
                    Next=Credits#{Winner=>maps:get(Winner,Credits)-Total},
                    put(S,Key,#{credits=>Next,ready=>maps:remove(E#execution.id,Ready),window=>Window,admissions=>Counts#{Own=>maps:get(Own,Counts,0)+1}}),ok
            end
    end.
eligible(A,C,Held,Counts)->
    K={App,_}=key(A),
    length([X || X<-Held,account(X)=:=K])<maps:get(account_limit,C) andalso
    length([X || X<-Held,element(1,account(X))=:=App])<maps:get(application_limit,C) andalso
    maps:get(K,Counts,0)<maps:get(rate_limit,C) andalso
    (maps:is_key(K,Counts) orelse map_size(Counts)<64).
live(S,#execution{project_id=P,result=#{intent:=I}},Now)->
    Now<maps:get(deadline_unix_ms,I) andalso case loom_store:get(S,projects,P) of
        {ok,#project{status=active}}->true;_->false end.
account(#execution{result=#{intent:=#{scope:=#{application:=A,tenant:=T}}}})->{A,T}.
key(#{application:=A,tenant:=T})->{A,T}.
get(S,K)->case loom_store:get(S,capacity_controls,K) of {ok,#capacity_control{data=D}}->D;_->none end.
put(S,K,D)->ok=loom_store:put(S,capacity_controls,#capacity_control{id=K,data=D}).
valid(A,C,Cmd) when is_map(Cmd)->
    Fields=case A of get->[pool];configure->[pool,command_id,expected_revision,limit,application_limit,account_limit,rate_limit,window_ms,accounts];_->[] end,
    Fields=/=[] andalso element(1,loom_protocol:validate(context,C))=:=ok andalso
    lists:sort(maps:keys(Cmd))=:=lists:sort(Fields) andalso id(maps:get(pool,Cmd)) andalso
    (A=:=get orelse (id(maps:get(command_id,Cmd)) andalso integer(maps:get(expected_revision,Cmd),0,9007199254740990) andalso
        lists:all(fun(K)->integer(maps:get(K,Cmd),0,1024) end,[limit,application_limit,account_limit]) andalso
        integer(maps:get(rate_limit,Cmd),1,1000000) andalso integer(maps:get(window_ms,Cmd),100,86400000) andalso accounts(maps:get(accounts,Cmd))));
valid(_,_,_)->false.
accounts(L) when is_list(L),length(L)>0,length(L)=<64 ->
    lists:all(fun(#{application:=A,tenant:=T,weight:=W}=V)->map_size(V)=:=3 andalso id(A) andalso id(T) andalso integer(W,1,100);(_)->false end,L)
        andalso length(lists:usort([key(V)||V<-L]))=:=length(L);
accounts(_)->false.
id(B)->is_binary(B) andalso byte_size(B)>0 andalso byte_size(B)=<256 andalso unicode:characters_to_binary(B)=:=B.
integer(N,A,B)->is_integer(N) andalso N>=A andalso N=<B.
err(C)->loom_workflow:error_result(C).

usage(S,N)->
    case loom_store:pool_attempts(S,N,1024) of
        {error,_}->#{status=>query_limit_exceeded};
        {ok,Rows}->#{status=>available,queued=>length([E || E<-Rows,pending(E)]),
            held=>length([E || E<-Rows,held(E)]),
            retained_sessions=>length([E || E<-Rows,held(E),not loom_store_accounting:held(E)])}
    end.
