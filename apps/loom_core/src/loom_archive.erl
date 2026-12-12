%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_archive).
-include_lib("loom_store/include/loom_store.hrl").
-export([run/4, settled/2, unmeasured/1]).

run(archive_read,O,C,Cmd)->read(O,loom_services:store(O),maps:get(scope,C),maps:get(workflow_id,Cmd));
run(archive_list,O,C,Cmd)->
    S=loom_services:store(O),Sc=maps:get(scope,C),
    Rows=loom_store_lifecycle:page(S,Sc,archive,maps:get(after_id,Cmd),maps:get(limit,Cmd)),
    {ok,#{schema_version=>1,entries=>[public(D)||#lifecycle{data=D}<-Rows],next_after=>next(Rows)}};
run(Action,O,C,Cmd)->
    S=loom_services:store(O),Sc=maps:get(scope,C),Id=maps:get(workflow_id,Cmd),
    case scoped(S,Sc,Id) of
        {ok,P}->case Action of
            archive_read -> read(O,S,Sc,Id);
            archive_prepare -> prepare(O#{lifecycle_context=>C},S,Sc,Cmd,P);
            archive_prune -> prune(O#{lifecycle_context=>C},S,Sc,Cmd,P)
        end;
        Error->Error
    end.

prepare(O,S,Sc,Cmd,P)->
    Id=P#project.id,
    case loom_store_lifecycle:get(S,Sc,archive,Id) of
        #{revision:=Revision,activated:=true}=Saved when Revision=:=map_get(expected_revision,Cmd)->{ok,public(Saved)};
        _ ->
            %% Read a coherent, complete bundle. External IO never runs in SQL.
            Bundle=loom_store_lifecycle:bundle(S,Id),
            [{projects,_,PB}|_]=Bundle,Current=loom_pg_records:decode(PB),
            case eligible(Current,S,Sc,Cmd) of
                ok ->
                    Snapshot=loom_workflow:snapshot(Current,O),
                    Parts=[#{table=>T,key=>K,hash=>hash(B),bytes=>byte_size(B)}||{T,K,B}<-Bundle],
                    Manifest=#{schema_version=>1,instance_id=>maps:get(instance_id,O),scope=>Sc,
                        workflow_id=>Id,revision=>maps:get(expected_revision,Cmd),parts=>Parts,
                        snapshot=>Snapshot,bytes=>lists:sum([byte_size(B)||{_,_,B}<-Bundle])},
                    MB=loom_pg_records:encode(Manifest),MH=hash(MB),
                    case write_all(O,[{hash(B),B}||{_,_,B}<-Bundle]++[{MH,MB}]) of
                        ok->write_transaction(O,S,Cmd,fun()->
                            case loom_store_lifecycle:bundle(S,Id)=:=Bundle of
                                false->err(stale_revision);
                                true->D=#{workflow_id=>Id,revision=>maps:get(expected_revision,Cmd),
                                    manifest_digest=>MH,bytes=>maps:get(bytes,Manifest),state=>prepared,activated=>false},
                                    loom_store_lifecycle:put(S,Sc,archive,Id,D),{ok,public(D)}
                            end
                        end);
                        Error->Error
                    end;
                Error->Error
            end
    end.

prune(O,S,Sc,Cmd,P)->
    Id=P#project.id,
    case loom_store_lifecycle:get(S,Sc,archive,Id) of
        #{manifest_digest:=Hash,revision:=Rev}=D when Hash=:=map_get(manifest_digest,Cmd),Rev=:=map_get(expected_revision,Cmd)->
            case verify(O,Hash,Sc,Id) of
                {ok,Manifest}->Result=write_transaction(O,S,Cmd,fun()->
                    case maps:get(activated,D) of
                        true->{ok,public(D)};
                        false ->
                            Bundle=loom_store_lifecycle:bundle(S,Id),
                            Parts=[#{table=>T,key=>K,hash=>hash(B),bytes=>byte_size(B)}||{T,K,B}<-Bundle],
                            [{projects,_,PB}|_]=Bundle,Current=loom_pg_records:decode(PB),
                            case {Parts=:=maps:get(parts,Manifest),eligible(Current,S,Sc,Cmd)} of
                                {true,ok}->
                                    lists:foreach(fun({T,K,B})->compact(S,T,K,loom_pg_records:decode(B),Hash) end,Bundle),
                                    Next=D#{activated=>true,state=>pruned},loom_store_lifecycle:put(S,Sc,archive,Id,Next),{ok,public(Next)};
                                {_,{error,_}=Error}->Error;
                                _->err(stale_revision)
                            end
                    end
                end),
                case Result of
                    {ok,_}->loom_project_sup_sup:stop_project(maps:get(project_manager,O),Id),Result;
                    _->Result
                end;
                Error->Error
            end;
        _->err(archive_not_verified)
    end.
read(O,S,Sc,Id)->case loom_store_lifecycle:get(S,Sc,archive,Id) of
    #{manifest_digest:=Hash}=D->case verify(O,Hash,Sc,Id) of
        {ok,M}->{ok,(public(D))#{snapshot=>maps:get(snapshot,M)}};
        Error->Error end;
    _->err(not_found)
end.
verify(O,Hash,Sc,Id)->
    case fetch(O,Hash) of
        {ok,B}->case loom_pg_codec:decode(B) of
            {ok,#{instance_id:=Instance,scope:=Sc,workflow_id:=Id,parts:=Parts}=M} when length(Parts)=<10000 ->
                case Instance=:=maps:get(instance_id,O) andalso lists:sum([maps:get(bytes,P)||P<-Parts])=<16777216 of
                    false->err(archive_corrupt);
                    true->case lists:all(fun(#{hash:=H,bytes:=Size})->
                        case fetch(O,H) of {ok,V}->byte_size(V)=:=Size;_->false end
                    end,Parts) of true->{ok,M};false->err(archive_corrupt) end
                end;
            _->err(archive_corrupt)
        end;
        Error->Error
    end.
write_all(_,[])->ok;
write_all(#{archive:=#{module:=M,options:=Opts}}=O,[{H,B}|Rest])->
    try M:put(H,B,Opts#{instance_id=>maps:get(instance_id,O)}) of
        ok->case fetch(O,H) of {ok,B}->write_all(O,Rest);_->err(archive_corrupt) end;
        _->err(archive_unavailable)
    catch _:_ ->err(archive_unavailable) end;
write_all(_,_) ->err(archive_not_configured).
fetch(#{archive:=#{module:=M,options:=Opts}},H)->
    try M:get(H,Opts) of
        {ok,B} when byte_size(B)=<4194304->case hash(B)=:=H of true->{ok,B};false->err(archive_corrupt) end;
        _->err(archive_unavailable)
    catch _:_ ->err(archive_unavailable) end;
fetch(_,_) ->err(archive_not_configured).

eligible(P,S,Sc,Cmd)->
    W=loom_workflow:metadata(P),Age=maps:get(min_age_ms,loom_lifecycle:policy(S,Sc)),
    case lists:member(P#project.status,[completed,failed,cancelled,rejected]) andalso
            not maps:is_key(archive_digest,W) andalso maps:get(revision,W)=:=maps:get(expected_revision,Cmd) andalso
            maps:get(finished_at,W,9007199254740991)+Age=<loom_clock:now_ms() of
        false->err(archive_ineligible);
        true->case settled(P,S) of true->ok;false->err(archive_unsettled) end
    end.

%% Nothing of the run is still open: no held reservation, an exactly known charge
%% (or none measured at all), no live remote session, every provider call settled,
%% no pending notification.
settled(P,S)->
    Es=loom_store:workflow_records(S,executions,P#project.id),
    Safe=lists:all(fun(E)->
        not loom_store_accounting:held(E) andalso not loom_store_accounting:pool_held(E) andalso
        case loom_store_accounting:charge(E) of
            N when is_integer(N)->maps:is_key(budget_usage,E#execution.result) orelse N=:=0;
            unknown->unmeasured(E)
        end andalso
        case maps:get(runtime_session,maps:get(remote_worker,E#execution.result,#{}),none) of
            none->true;#{state:=stopped}->true;_->false end andalso
        lists:all(fun(#usage_call{data=D})->maps:is_key(settlement,D) end,loom_store:usage_calls(S,E#execution.id))
    end,Es),
    PendingNotifications=lists:any(fun
        ({notifications,_,B})->N=loom_pg_records:decode(B),N#notification.status=:=pending;
        (_)->false
    end,loom_store_lifecycle:bundle(S,P#project.id)),
    Safe andalso not PendingNotifications.

%% An attempt of an instance that accounts for no cost (no budget, no provider
%% call liability): its charge is unknown because nothing measures it, not because
%% it is unsettled. It counts as nothing.
unmeasured(#execution{result=R})->
    not lists:any(fun(K)->maps:is_key(K,R) end,[budget,budget_usage,call_liability,call_usage_overflow]).

compact(S,projects,_,P,Hash)->
    W=loom_workflow:metadata(P),Small=loom_workflow:metadata(loom_store_query:compact(P)),
    Keep=maps:with([digest,orchestrated_parent,orchestrated_step,orchestrated_item],W),
    Def=maps:get(definition,Small),
    Next=maps:merge(Small#{definition=>Def#{limits=>maps:get(limits,maps:get(definition,W))}},Keep#{archive_digest=>Hash,commands=>#{}}),
    loom_store:put(S,projects,P#project{planning_context=#{workflow=>Next}});
compact(S,tasks,_,T,_)->loom_store:put(S,tasks,T#task{execution_history=[]});
compact(S,executions,_,E,_)->
    R=E#execution.result,
    Keep=maps:with([budget,capacity,budget_usage,budget_receipt,budget_corrections,pool],R),
    Remote=maps:with([runtime_session,pool_granted],maps:get(remote_worker,R,#{})),
    Next=Keep#{archived=>true,remote_worker=>Remote},
    loom_store:put(S,executions,E#execution{output= <<>>,result=Next});
compact(S,T,K,_,_) when T=:=events;T=:=activity;T=:=notifications;T=:=journal_entries;T=:=stream_entries ->loom_store:delete(S,T,K);
compact(_,_,_,_,_)->ok.
scoped(S,Sc,Id)->case loom_store:get(S,projects,Id) of
    {ok,P=#project{planning_context=#{workflow:=#{context:=#{scope:=Sc}}}}}->{ok,P};
    _->err(not_found) end.
public(D)->(maps:without([activated],D))#{schema_version=>1}.
next([])->null;
next(Rows)->{_,_,Id}=(lists:last(Rows))#lifecycle.id,Id.
hash(B)->binary:encode_hex(crypto:hash(sha256,B),lowercase).
err(C)->loom_workflow:error_result(C).

write_transaction(O,S,Cmd,F)->
    loom_store:authorized_transaction(S,fun()->ok end,
        fun(_)->loom_authorization:check(O,lifecycle_archive,maps:get(lifecycle_context,O),#{command=>Cmd}) end,
        fun(_)->F() end).
