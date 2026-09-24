#!/usr/bin/env escript
%%! +S 2:2
-mode(compile).
main([Mode,Source,Target])->
    "1"=os:getenv("LOOM_PG_STAGING_TEST"),
    ok=code:add_paths([filename:join(["_build/default/lib",App,"ebin"])||App<-["epgsql","pooler","loom_store","loom_core"]]),
    ok=loom_pg_vocabulary:prepare(),
    {ok,Digests}=mnesia:traverse_backup(Source,mnesia_backup,unused,read_only,fun(R,A)->
        case gate(R) of none->{[],A};{I,W,D}->
            Cmd=command(W,D),{ok,H}=loom_protocol:digest(gate_decision,Cmd),
            {[],A#{{I,W,maps:get(command_id,Cmd)}=>H}} end
    end,#{}),
    {ok,Count}=mnesia:traverse_backup(Source,mnesia_backup,Target,mnesia_backup,
        fun(R,N)->change(Mode,R,Digests,N) end,0),true=Count>0.
change("signature",R={loom_scoped_records,{I,projects,W},_,P},Ds,N)->
    C=element(6,P),Meta=maps:get(workflow,C),
    Commands=maps:map(fun(K,V)->case maps:find({I,W,K},Ds) of {ok,H}->V#{digest:=H};error->V end end,maps:get(commands,Meta)),
    {[setelement(4,R,setelement(6,P,C#{workflow:=Meta#{commands:=Commands}}))],N};
change("signature",R,_,N)->case gate(R) of
    none->{[R],N};{_,_,D}->E=element(4,R),Payload=element(6,E),
        {[setelement(4,R,setelement(6,E,Payload#{data:=D#{<<"receipt_ref">>:=binary:copy(<<"0">>,64)}}))],N+1} end;
change("schedule",{loom_scoped_records,K={_,workflow_schedules,_},NS,{workflow_schedule,Id,D}},_,N)->
    {[{loom_scoped_records,K,NS,{workflow_schedule,Id,D#{enabled:=true,next_due:=maps:get(start_at_unix_ms,maps:get(template,D))}}}],N+1};
change(_,R,_,N)->{[R],N}.
gate({loom_scoped_records,{I,events,_},_,E})->
    case element(6,E) of #{data:=D=#{<<"gate_id">>:=_}}->{I,element(3,E),D};_->none end;
gate(_)->none.
command(W,D)->
    Fields=[command_id,expected_revision,gate_id,candidate_digest,evidence_digest,policy_version],
    (maps:from_list([{K,maps:get(atom_to_binary(K),D)}||K<-Fields]))#{schema_version=>1,workflow_id=>W,
        receipt_ref=>binary:copy(<<"0">>,64),decision=>case maps:get(<<"decision">>,D) of <<"approve">>->approve;<<"reject">>->reject end}.
