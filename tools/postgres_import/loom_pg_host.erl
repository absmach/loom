%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Reviewed offline adapter for the pinned dashboard host. No policy callbacks.
-module(loom_pg_host).
-export([inventory/1,project/3,verify/3,authority/3,options/3,authorize/4,key/2,vocabulary/0]).
-include_lib("loom_store/include/loom_store.hrl").
-define(NS,<<"dashboard-host-effects">>).
vocabulary()->[document].
inventory(M)->
    _=vocabulary(),
    Names=maps:keys(maps:get(<<"host_migrations">>,M)),
    Required=[<<"dashboard_host_drafts">>,<<"dashboard_host_effect_receipts">>,<<"dashboard_host_remote_submissions">>],
    need(lists:all(fun(N)->lists:member(N,Names) end,Required) andalso
        lists:all(fun(N)->lists:member(N,[<<"restore_fixture_host_settings">>|Required]) end,Names),unresolved_host_state),
    maps:foreach(fun(_,V)->need(V=:= <<"dashboard-v1">>,unsupported_host_migration) end,maps:get(<<"host_migrations">>,M)).
project(P,Hosts,Replay)->
    Effects=values(Hosts,<<"dashboard_host_effect_receipts">>),
    [[ '$loom_host_effect_schema',#{version:=1,limit:=Limit,count:=Count}]]= [V||V=[K,_]<-Effects,is_atom(K)],
    need(Count=:=length(Effects)-1 andalso Count=<Limit andalso Limit>0,invalid_host_state),
    put(P,Replay,"loom.effect_namespaces",["namespace"],["namespace","capacity","retained_count"],[?NS,Limit,Count]),
    lists:foreach(fun
        (['$loom_host_effect_schema',_])->ok;
        ([K,#{version:=1,binding:=B,result:=R}])->
            put(P,Replay,"loom.effects",["namespace","operation_key"],
                ["namespace","operation_key","binding","state","payload"],
                [?NS,enc(K),B,atom_to_binary(maps:get(outcome,R)),enc(R)])
    end,Effects),
    lists:foreach(fun([K,V])->put(P,Replay,"public.dashboard_host_drafts",["operation_key"],
        ["operation_key","output"],[term_to_binary(K,[deterministic]),enc(V)]) end,values(Hosts,<<"dashboard_host_drafts">>)),
    lists:foreach(fun([K,{B,R}])->need(byte_size(B)=:=32,invalid_host_state),
        put(P,Replay,"public.dashboard_host_submissions",["operation_key"],
            ["operation_key","binding","result"],[term_to_binary(K,[deterministic]),B,enc(R)])
        end,values(Hosts,<<"dashboard_host_remote_submissions">>)),
    lists:foreach(fun([K,V])->need(lists:member(K,[receipt_key,unrelated_host_data]),unresolved_host_state),
        put(P,Replay,"public.dashboard_host_migration_settings",["setting_key"],["setting_key","payload"],[atom_to_binary(K),enc(V)])
        end,values(Hosts,<<"restore_fixture_host_settings">>)),
    length(Hosts).
key(P,Key)->put(P,false,"public.dashboard_host_migration_settings",["setting_key"],
    ["setting_key","payload"],[<<"receipt_key">>,enc(Key)]).
verify(P,Hosts,Key)->
    project(P,Hosts,true),
    Checks=[{"loom.effects",length(values(Hosts,<<"dashboard_host_effect_receipts">>))-1},
        {"loom.effect_namespaces",1},{"loom.receiver_identities",0},{"loom.outbox_namespaces",0},{"loom.outbox",0},
        {"public.dashboard_host_drafts",length(values(Hosts,<<"dashboard_host_drafts">>))},
        {"public.dashboard_host_submissions",length(values(Hosts,<<"dashboard_host_remote_submissions">>))},
        {"public.dashboard_host_migration_settings",1+length([K||[K,_]<-values(Hosts,<<"restore_fixture_host_settings">>),K=/=receipt_key])}],
    lists:foreach(fun({T,N})->{ok,_,[{Actual}]}=q(P,["SELECT count(*) FROM ",T],[]),need(N=:=Actual,host_projection_conflict) end,Checks),
    put(P,true,"public.dashboard_host_migration_settings",["setting_key"],["setting_key","payload"],[<<"receipt_key">>,enc(Key)]),
    case [V||[receipt_key,V]<-values(Hosts,<<"restore_fixture_host_settings">>)] of
        []->ok;[Key]->ok;_->throw({stage,host_authority_mismatch}) end.
%% An independently trusted, expiring authority snapshot supplies current contexts
%% and the host policy identity. No source record can grant itself authority.
authority(Rows,Hosts,A)->
    Key=maps:get(key,A),
    Intents=[E||{_,executions,#execution{result=#{intent:=E}}}<-Rows],
    lists:foreach(fun
        (['$loom_host_effect_schema',_])->ok;
        ([K,#{version:=1,binding:=Digest,result:=Result}])->
            [Intent]=[E||E<-Intents,maps:with([instance_id,scope,operation_id],E)=:=K],
            {ok,Digest}=loom_protocol:digest(operation,Intent),{ok,_}=loom_protocol:validate_result(Intent,Result),
            need(lists:member(maps:get(outcome,Result),[running,completed,cancelled]) andalso maps:is_key(receipt_ref,Result),invalid_host_evidence)
    end,values(Hosts,<<"dashboard_host_effect_receipts">>)),
    lists:foreach(fun([K,Output])->
        [#{result:=#{outcome:=completed,output:=Output}}]=[R||[EK,R]<-values(Hosts,<<"dashboard_host_effect_receipts">>),EK=:=K]
    end,values(Hosts,<<"dashboard_host_drafts">>)),
    lists:foreach(fun([K,{Binding,Result}])->
        [E]=[V||V<-Intents,maps:with([instance_id,scope,operation_id],V)=:=K],
        need(Binding=:=crypto:hash(sha256,term_to_binary(E,[deterministic])),invalid_host_evidence),
        {ok,_}=loom_protocol:validate_result(E,Result)
    end,values(Hosts,<<"dashboard_host_remote_submissions">>)),
    lists:foreach(fun({I,projects,P})->
        W=loom_workflow:metadata(P),C=maps:get(context,W),allowed(C,A),
        need(maps:get(status,maps:get(retry_schedule,W,#{}),none)=/=scheduled,schedules_not_paused),
        O=options(I,Rows,A),
        need(maps:get(resume_contract,W,missing)=:=loom_continuation:contract(maps:get(definition,W),O#{authorization:=#{module=>'Elixir.DashboardHost.Policy'}}),host_policy_mismatch),
        lists:foreach(fun(K)->case maps:find(K,W) of
            {ok,#{context:=Context}}->allowed(Context,A);_->ok end end,[continuation,pending_retry,retry_schedule]),
        %% Every retained approval event binds the original command digest and HMAC.
        Events=[E||{J,events,E}<-Rows,J=:=I,E#event.project_id=:=P#project.id],
        lists:foreach(fun(E)->audit(E,P,C,Key,A) end,Events),
        lists:foreach(fun(T)->
            Gate=loom_workflow:gate(P,T#task.id,O),G=maps:get(gate_id,Gate),
            need(lists:any(fun(#event{type=Type,payload=Payload})->
                Type=:=workflow_gate_decided andalso maps:get(<<"gate_id">>,maps:get(data,Payload,#{}),undefined)=:=G
            end,Events),missing_host_evidence)
        end,[T||{J,tasks,T}<-Rows,J=:=I,T#task.project_id=:=P#project.id,T#task.worker_type=:=gate,
            lists:member(T#task.status,[completed,rejected])])
    end,[R||R={_,projects,_}<-Rows]),
    lists:foreach(fun({_,executions,E})->attempt(E,Hosts,Key) end,[R||R={_,executions,_}<-Rows]),
    lists:foreach(fun({_,workflow_schedules,#workflow_schedule{data=D}})->
        allowed(maps:get(context,D),A),need(not maps:get(enabled,D) andalso maps:get(pending,D)=:=null,schedules_not_paused)
    end,[R||R={_,workflow_schedules,_}<-Rows]),
    ok.
audit(#event{payload=#{data:=D}},P,C,Key,A)->
    case maps:find(<<"gate_id">>,D) of
        error->ok;
        {ok,_}->
            Context=C#{actor:=(maps:get(actor,C))#{id:=maps:get(<<"actor_id">>,D)}},allowed(Context,A),
            Fields=[command_id,expected_revision,gate_id,candidate_digest,evidence_digest,policy_version,receipt_ref],
            Cmd=(maps:from_list([{K,maps:get(atom_to_binary(K),D)}||K<-Fields]))#{schema_version=>1,
                workflow_id=>P#project.id,decision=>case maps:get(<<"decision">>,D) of <<"approve">>->approve;<<"reject">>->reject end},
            {ok,Digest}=loom_protocol:digest(gate_decision,Cmd),W=loom_workflow:metadata(P),
            need(maps:get(digest,maps:get(maps:get(command_id,Cmd),maps:get(commands,W)))=:=Digest,invalid_host_signature),
            need(maps:get(receipt_ref,Cmd)=:=mac(Key,{Context,maps:remove(receipt_ref,Cmd)}),invalid_host_signature)
    end;
audit(_,_,_,_,_)->ok.
attempt(#execution{result=D},Hosts,Key)->
    case maps:find(intent,D) of
        error->ok;
        {ok,E}->
            lists:foreach(fun(K)->case maps:find(K,D) of
                {ok,R} when is_map(R)->evidence(E,R,Hosts,Key);_->ok end end,[operation_result,result]),
            case maps:find(retry,D) of {ok,#{certificate:=R}}->evidence(E,R,Hosts,Key);_->ok end,
            lists:foreach(fun(R)->evidence(E,R,Hosts,Key) end,maps:get(budget_corrections,D,[]))
    end.
evidence(E,R,Hosts,Key)->
    Op=maps:get(operation,E),Outcome=maps:get(outcome,R,undefined),
    case Outcome of
        uncertain->need(not maps:is_key(receipt_ref,R),invalid_host_evidence);
        _ when Op=:= <<"fixture.repair_assess">>;Op=:= <<"fixture.repair_apply">>->
            need(maps:get(receipt_ref,R,missing)=:=mac(Key,{E,maps:remove(receipt_ref,R)}),invalid_host_signature);
        _ when Op=:= <<"fixture.draft">>;Op=:= <<"fixture.review">>->
            need(not maps:is_key(usage_microunits,R) orelse
                (maps:get(usage_microunits,R)=:=0 andalso maps:get(receipt_ref,R)=:= <<"fixture-free-usage">>),invalid_host_evidence);
        _ when Op=:= <<"fixture.effect">>;Op=:= <<"fixture.remote">>->
            K=maps:with([instance_id,scope,operation_id],E),
            {ok,B}=loom_protocol:digest(operation,E),
            Saved=[V||[K0,#{binding:=B0,result:=V}]<-values(Hosts,<<"dashboard_host_effect_receipts">>),K0=:=K,B0=:=B],
            case Saved of [Original]->
                {ok,_}=loom_protocol:validate_result(E,Original),
                Retry=case {maps:get(<<"mode">>,maps:get(<<"workflow">>,maps:get(input,E)),undefined),maps:get(generation,E),maps:get(outcome,Original)} of
                    {<<"retryable">>,1,cancelled}->Original#{outcome:=safely_retryable};_->Original end,
                Remote=Original#{remote_ref=><<"remote-",(loom_pg_stage:hash(term_to_binary(maps:with([instance_id,scope,operation_id,generation],E),[deterministic])))/binary>>},
                Submissions=[V||[K0,{_,V}]<-values(Hosts,<<"dashboard_host_remote_submissions">>),K0=:=K],
                Valid=[Original,usage(E,Original),usage(E,Retry)]++case Op of <<"fixture.remote">>->[usage(E,Remote)|Submissions];_->[] end,
                need(lists:member(R,Valid),invalid_host_evidence);
                _->throw({stage,missing_host_evidence}) end;
        _->throw({stage,unsupported_host_operation})
    end.
usage(#{budget:=_},R=#{outcome:=O}) when O=:=completed;O=:=failed;O=:=cancelled;O=:=safely_retryable->R#{usage_microunits=>7};
usage(_,R)->R.
options(I,Rows,A)->
    Base=#{effect=>read_only,reserve_microunits=>0,module=>'Elixir.DashboardHost.Operation'},
    Registry=maps:from_list([{{N,<<"1">>},case N of
        <<"fixture.effect">>->Base#{effect:=idempotent_mutation,reserve_microunits:=20};
        <<"fixture.remote">>->Base#{module:='Elixir.DashboardHost.RemoteOperation',effect:=idempotent_mutation,reserve_microunits:=20,dispatch=>submit};
        <<"fixture.repair_assess">>->Base#{module:='Elixir.DashboardHost.RepairOperation'};
        <<"fixture.repair_apply">>->Base#{module:='Elixir.DashboardHost.RepairOperation'};
        _->Base end}||N<-[<<"fixture.draft">>,<<"fixture.review">>,<<"fixture.effect">>,<<"fixture.remote">>,<<"fixture.repair_assess">>,<<"fixture.repair_apply">>]]),
    Store=loom_pg_snapshot:new(I,Rows),{ok,#capacity_control{data=B}}=loom_store:get(Store,capacity_controls,operation_budget),
    #{instance_id=>I,store=>Store,operations=>Registry,budget_microunits=>maps:get(budget_microunits,B),
      authorization=>#{module=>?MODULE,options=>A},activity=>#{module=>offline},profile=>embedded}.
authorize(_,C,_,A)->case lists:member(C,maps:get(contexts,A)) of true->allow;false->deny end.
allowed(C,A)->need(authorize(read,C,#{},A)=:=allow,host_authority_denied),
    need(maps:get(application,maps:get(scope,C))=:= <<"dashboard-demo">> andalso
        maps:get(tenant,maps:get(scope,C))=:= <<"demo">> andalso
        maps:get(authority_ref,maps:get(actor,C))=:= <<"fixture-grant">>,host_authority_denied).
values(H,N)->[V||{T,V}<-H,T=:=N].
mac(K,V)->binary:encode_hex(crypto:mac(hmac,sha256,K,term_to_binary(V,[deterministic])),lowercase).
enc(V)->{ok,B}=loom_pg_codec:encode(V),B.
put(P,Replay,T,Keys,Cols,Vs)->
    Map=maps:from_list(lists:zip(Cols,Vs)),
    Where=lists:join(" AND ",[[K,"=$",integer_to_list(N)]||{K,N}<-lists:zip(Keys,lists:seq(1,length(Keys)))]),
    {ok,_,Rows}=q(P,["SELECT ",lists:join(",",Cols)," FROM ",T," WHERE ",Where],[maps:get(K,Map)||K<-Keys]),
    case {Rows,Replay} of
        {[],false}->{ok,1}=q(P,["INSERT INTO ",T," (",lists:join(",",Cols),") VALUES (",
            lists:join(",",[["$",integer_to_list(N)]||N<-lists:seq(1,length(Vs))]),")"],Vs);
        {[Row],_}->need(Row=:=list_to_tuple(Vs),host_projection_conflict);
        _->throw({stage,host_projection_conflict}) end.
q(P,S,A)->loom_pg_stage:q(P,S,A).
need(B,R)->loom_pg_stage:need(B,R).
