%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-module(loom_lifecycle).
-include_lib("loom_store/include/loom_store.hrl").
-export([request/4,policy/2,admission/2,digest/1,id/1]).

request(Instance,A,C,Cmd)->
    case valid(A,C,Cmd) of
        false->err(invalid_request);
        true->loom_api:command(fun()->
            O0=loom_instance:options(Instance),
            O=O0#{project_manager=>loom_instance:service(Instance,loom_project_sup_sup)},S=loom_services:store(O),Sc=maps:get(scope,C),
            case lists:member(A,[archive_prepare,archive_prune,archive_read,archive_list,
                    restore_status,restore_begin,restore_reconcile,restore_open,restore_preview,restore_settle,scope_status,scope_retire,scope_expire,archive_gc_preview,archive_gc_prune,
                    retention_expire]) of
                true->external(A,O,C,Cmd);
                false->loom_store:authorized_transaction(S,
                    fun()->evidence(S,Sc,A,Cmd) end,
                    fun(E)->loom_authorization:check(O,permission(A),C,#{command=>Cmd,evidence=>E}) end,
                    fun(_)->receipt(S,Sc,A,C,Cmd,fun()->local(A,O,C,Cmd) end) end)
            end
        end)
    end.
external(A,O,C,Cmd)->
    S=loom_services:store(O),Sc=maps:get(scope,C),
    E=loom_store:read_transaction(S,fun()->evidence(S,Sc,A,Cmd) end),
    case loom_authorization:check(O,permission(A),C,#{command=>Cmd,evidence=>E}) of
        ok->external_receipt(S,Sc,A,C,Cmd,fun()->
            case A of
                X when X=:=restore_preview;X=:=restore_settle->loom_restore_active:run(A,O,C,Cmd);
                X when X=:=scope_status;X=:=scope_retire;X=:=scope_expire->loom_retirement:run(A,O,C,Cmd);
                X when X=:=restore_status;X=:=restore_begin;X=:=restore_reconcile;X=:=restore_open->loom_recovery:run(A,O,C,Cmd);
                _->global:trans({{loom_archive,maps:get(instance_id,O)},self()},fun()->
                    case A of
                        X when X=:=archive_gc_preview;X=:=archive_gc_prune->loom_archive_gc:run(A,O,C,Cmd);
                        retention_expire->loom_retention:run(O,C,Cmd);
                        _->loom_archive:run(A,O,C,Cmd)
                    end end,[node()])
            end
        end);
        Error->Error
    end.
external_receipt(S,Sc,A,C,Cmd,F)->
    case maps:find(command_id,Cmd) of
        error->F();
        {ok,Id}->
            Hash=digest({A,Cmd,maps:get(id,maps:get(actor,C))}),
            Binding=loom_store:transaction(S,fun()->
                case loom_store_lifecycle:get(S,Sc,receipt,Id) of
                    #{digest:=Hash,reply:=Reply}->{replay,Reply};
                    #{digest:=Hash,state:=pending}->proceed;
                    none->
                        case maps:get(lifecycle_rows,loom_store_lifecycle:account_counts(S,Sc))<maps:get(max_lifecycle_rows,policy(S,Sc))-2
                                orelse lists:member(A,[restore_begin,restore_reconcile,restore_open,restore_settle,scope_retire,scope_expire,archive_gc_prune]) of
                            true->loom_store_lifecycle:put(S,Sc,receipt,Id,#{digest=>Hash,state=>pending}),proceed;
                            false->err(quota_exceeded)
                        end;
                    _->err(idempotency_conflict)
                end
            end),
            case Binding of
                {replay,Reply}->{ok,Reply};
                proceed->case F() of
                    {ok,D}->Reply=D#{schema_version=>1},
                        loom_store_lifecycle:put(S,Sc,receipt,Id,#{digest=>Hash,reply=>Reply}),{ok,Reply};
                    Error->Error
                end;
                Error->Error
            end
    end.
permission(A) when A=:=import_open;A=:=import_chunk;A=:=import_preview;A=:=import_activate;
    A=:=history_list;A=:=history_correct ->lifecycle_accounting;
permission(A) when A=:=restore_preview;A=:=restore_settle;A=:=restore_status;A=:=restore_begin;A=:=restore_reconcile;A=:=restore_open ->lifecycle_recovery;
permission(A) when A=:=archive_gc_preview;A=:=archive_gc_prune;A=:=archive_read;A=:=archive_list;A=:=archive_prepare;A=:=archive_prune ->lifecycle_archive;
permission(_)->lifecycle_admin.
evidence(S,Sc,_,Cmd)->
    #{policy=>policy(S,Sc),batch=>case maps:find(batch_id,Cmd) of
        {ok,Id}->loom_store_lifecycle:get(S,Sc,batch,Id);_->none end,
      history=>case maps:find(call_id,Cmd) of
        {ok,Call}->loom_store_lifecycle:get(S,Sc,history,Call);_->none end}.

receipt(S,Sc,A,C,Cmd,F)->
    case maps:find(command_id,Cmd) of
        error->F();
        {ok,Id}->
            Hash=digest({A,Cmd,maps:get(id,maps:get(actor,C))}),
            case loom_store_lifecycle:get(S,Sc,receipt,Id) of
                #{digest:=Hash,reply:=Reply}->{ok,Reply};
                none->
                    case lists:member(A,[policy_set,service_configure]) orelse maps:get(lifecycle_rows,loom_store_lifecycle:account_counts(S,Sc))<maps:get(max_lifecycle_rows,policy(S,Sc))-2 of
                        false->err(quota_exceeded);
                        true->case F() of
                            {ok,Reply}->loom_store_lifecycle:put(S,Sc,receipt,Id,#{digest=>Hash,reply=>Reply}),{ok,Reply};
                            Error->Error
                        end
                    end;
                _->err(idempotency_conflict)
            end
    end.

local(A,O,C,Cmd) when A=:=service_status;A=:=service_configure->loom_service_control:run(A,O,C,Cmd);
local(policy_get,O,C,_)->{ok,policy(loom_services:store(O),maps:get(scope,C))};
local(policy_set,O,C,Cmd)->
    S=loom_services:store(O),Sc=maps:get(scope,C),Old=policy(S,Sc),
    case maps:get(expected_revision,Cmd)=:=maps:get(revision,Old) of
        false->err(stale_revision);
        true->Next=(maps:without([command_id,expected_revision],Cmd))#{schema_version=>1,revision=>maps:get(revision,Old)+1},
            loom_store_lifecycle:put(S,loom_store_lifecycle:account_scope(Sc),policy,<<"current">>,Next),{ok,Next}
    end;
local(status,O,C,_)->
    S=loom_services:store(O),Sc=maps:get(scope,C),
    Historical=scoped_accounting(S,Sc,<<>>,#{rows=>0,microunits=>0,tokens=>0,unknown=>false}),
    Native=loom_store_lifecycle:scope_usage(S,Sc),
    Imports=[(maps:with([batch_id,source,unit_version,expected_rows,state],D))#{received_rows=>length(maps:get(rows,D))}
        ||#lifecycle{data=D}<-loom_store_lifecycle:page(S,Sc,batch,<<>>,32)],
    {ok,#{schema_version=>1,policy=>policy(S,Sc),storage=>loom_store_lifecycle:counts(S,Sc),account_usage=>loom_store_lifecycle:account_counts(S,Sc),
        accounting=>Historical,imports=>Imports,import_page_limit=>32,
        usage=>Native#{historical_microunits=>maps:get(microunits,Historical),
            total_microunits=>maps:get(native_microunits,Native)+maps:get(microunits,Historical),
            unknown=>maps:get(unknown,Native) orelse maps:get(unknown,Historical)},
        archive_configured=>is_map(maps:get(archive,O,undefined)),recovery_configured=>maps:is_key(recovery,O)}};
local(retention_candidates,O,C,Cmd)->
    S=loom_services:store(O),Sc=maps:get(scope,C),
    Rows=candidates(S,Sc,maps:get(after_id,Cmd),maps:get(limit,Cmd)),
    Age=maps:get(min_age_ms,policy(S,Sc)),Now=loom_clock:now_ms(),
    Eligible=[#{workflow_id=>P#project.id,revision=>maps:get(revision,W)}||P<-Rows,
        W<-[loom_workflow:metadata(P)],not maps:is_key(archive_digest,W),
        lists:member(P#project.status,[completed,failed,cancelled,rejected]),
        maps:get(finished_at,W,9007199254740991)+Age=<Now],
    {ok,#{schema_version=>1,candidates=>Eligible,next_after=>case Rows of []->null;_->(lists:last(Rows))#project.id end}};
local(A,O,C,Cmd)->loom_history_import:run(A,loom_services:store(O),maps:get(scope,C),Cmd,C).

policy(S,Sc)->case loom_store_lifecycle:get(S,loom_store_lifecycle:account_scope(Sc),policy,<<"current">>) of
    none->#{schema_version=>1,revision=>0,min_age_ms=>86400000,max_workflows=>100000,
        max_hot_workflows=>10000,max_history_rows=>10000,max_lifecycle_rows=>100000};
    D->D end.
admission(S,P)->
    case loom_service_control:admit(S,P) of ok->admission_quota(S,P);Error->Error end.
admission_quota(S,P)->
    Sc=maps:get(scope,maps:get(context,loom_workflow:metadata(P))),
    Policy=policy(S,Sc),Counts=loom_store_lifecycle:account_counts(S,Sc),
    case maps:get(workflows,Counts)<maps:get(max_workflows,Policy) andalso
            maps:get(hot_workflows,Counts)<maps:get(max_hot_workflows,Policy) of
        true->ok;false->err(quota_exceeded)
    end.
scoped_accounting(S,Sc,After,Acc)->
    Rows=loom_store_lifecycle:page(S,Sc,history,After,128),
    Next=lists:foldl(fun(#lifecycle{data=D},A)->
        U=case maps:get(accounting_included,D,true) of true->maps:get(microunits,D);false->0 end,T=maps:get(tokens,D),
        A#{rows=>maps:get(rows,A)+1,microunits=>maps:get(microunits,A)+number(U),
          tokens=>maps:get(tokens,A)+number(T),unknown=>maps:get(unknown,A) orelse U=:=null orelse T=:=null}
    end,Acc,Rows),
    case Rows of []->Next;_->{_,_,Id}=(lists:last(Rows))#lifecycle.id,scoped_accounting(S,Sc,Id,Next) end.
number(null)->0;
number(N)->N.
candidates({loom_store_pg,#{instance:=I}}=S,Sc,After,Limit)->
    {ok,_,Rows}=loom_pg_tx:query(S,"SELECT payload FROM loom.workflows WHERE instance_id=$1 AND scope=$2 AND workflow_id>$3 ORDER BY workflow_id LIMIT $4",[I,loom_pg_records:encode(Sc),After,Limit]),
    [loom_pg_collections:hydrate(S,loom_pg_records:decode(B))||{B}<-Rows];
candidates(S,Sc,After,Limit)->lists:sublist(lists:keysort(2,[P||P=#project{id=Id,planning_context=#{workflow:=#{context:=#{scope:=Scope}}}}<-loom_store:list(S,projects),Scope=:=Sc,Id>After]),Limit).

valid(A,C,Cmd) when is_map(C),is_map(Cmd)->
    Fields=fields(A),
    Fields=/=invalid andalso element(1,loom_protocol:validate(context,C))=:=ok andalso
    lists:sort(maps:keys(Cmd))=:=lists:sort(Fields) andalso
    (not lists:member(A,[scope_expire,retention_expire]) orelse maps:get(limit,Cmd)=<8) andalso
    (not lists:member(A,[archive_gc_preview,archive_gc_prune]) orelse maps:get(min_age_ms,Cmd)>=3600000) andalso
    lists:all(fun(K)->field(K,maps:get(K,Cmd)) end,Fields);
valid(_,_,_)->false.
fields(archive_gc_preview)->[after_id,limit,min_age_ms];
fields(archive_gc_prune)->[command_id,after_id,limit,min_age_ms,digest];
fields(restore_preview)->[workflow_id];
fields(restore_settle)->[command_id,workflow_id,expected_revision,expected_epoch,receipt_ref];
fields(scope_status)->[];
fields(scope_retire)->[command_id];
fields(scope_expire)->[command_id,limit];
fields(retention_expire)->[after_id,limit];
fields(service_status)->[];
fields(service_configure)->[command_id,expected_revision,state];
fields(status)->[];
fields(policy_get)->[];
fields(policy_set)->[command_id,expected_revision,min_age_ms,max_workflows,max_hot_workflows,max_history_rows,max_lifecycle_rows];
fields(archive_prepare)->[workflow_id,command_id,expected_revision];
fields(archive_prune)->[workflow_id,command_id,expected_revision,manifest_digest];
fields(archive_read)->[workflow_id];
fields(A) when A=:=archive_list;A=:=history_list;A=:=retention_candidates->[after_id,limit];
fields(import_open)->[command_id,batch_id,source,unit_version,expected_rows];
fields(import_chunk)->[command_id,batch_id,chunk_id,rows];
fields(import_preview)->[batch_id];
fields(import_activate)->[command_id,batch_id,digest];
fields(history_correct)->[command_id,call_id,expected_revision,microunits,tokens,receipt_ref];
fields(restore_status)->[];
fields(restore_begin)->[command_id,expected_epoch];
fields(A) when A=:=restore_reconcile;A=:=restore_open->[command_id,expected_epoch,receipt_ref];
fields(_)->invalid.
field(state,V)->lists:member(V,[open,draining]);
field(rows,V)->loom_history_import:valid_rows(V);
field(after_id,<<>>)->true;
field(limit,N)->integer(N,1,32);
field(expected_rows,N)->integer(N,1,4096);
field(min_age_ms,N)->integer(N,0,315360000000);
field(K,N) when K=:=max_workflows;K=:=max_hot_workflows;K=:=max_history_rows ->integer(N,0,1000000);
field(max_lifecycle_rows,N)->integer(N,100,1000000);
field(K,null) when K=:=microunits;K=:=tokens->true;
field(K,N) when K=:=expected_revision;K=:=expected_epoch;K=:=microunits;K=:=tokens->integer(N,0,9007199254740991);
field(K,V) when K=:=digest;K=:=manifest_digest ->id(V) andalso byte_size(V)=:=64;
field(_,V)->id(V).
integer(N,Min,Max)->is_integer(N) andalso N>=Min andalso N=<Max.
id(V)->is_binary(V) andalso byte_size(V)>0 andalso byte_size(V)=<256 andalso unicode:characters_to_binary(V)=:=V.
digest(V)->binary:encode_hex(crypto:hash(sha256,loom_pg_records:encode(V)),lowercase).
err(C)->loom_workflow:error_result(C).
