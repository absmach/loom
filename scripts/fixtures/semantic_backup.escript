#!/usr/bin/env escript
%%! +S 2:2
%% Deliberately malformed disposable backups that still satisfy archive layouts.
-mode(compile).
main(["extras",Source,Target])->
    ok=code:add_paths(filelib:wildcard("_build/default/lib/*/ebin")),
    ok=loom_pg_vocabulary:prepare(),
    F=fun
        ({schema,loom_scoped_records,Props}=R,A)->
            P1=lists:keystore(record_name,1,Props,{record_name,loom_import_receipt}),
            P2=lists:keystore(attributes,1,P1,{attributes,[instance_id,digest,receipt]}),
            {[R,{schema,loom_import_receipts,lists:keystore(index,1,P2,{index,[]})}],A};
        ({loom_scoped_records,{I,projects,_},_,R}=Row,false)->{[Row|extras(I,R)],true};
        ({loom_scoped_records,{I,capacity_controls,local_workers},NS,{capacity_control,local_workers,D}},A)->
            {[{loom_scoped_records,{I,capacity_controls,local_workers},NS,{capacity_control,local_workers,D#{revision:=1,max_workers:=0}}}],A};
        (R,A)->{[R],A}
    end,
    {ok,true}=mnesia:traverse_backup(Source,mnesia_backup,Target,mnesia_backup,F,false);
main([Mode,Source,Target])->
    F=fun(R,A)->case {Mode,R} of
        {"setting",{loom_scoped_records,{_,capacity_controls,operation_budget},_,_}}->{[],A};
        _->{[alter(Mode,R)],A} end end,
    {ok,ok}=mnesia:traverse_backup(Source,mnesia_backup,Target,mnesia_backup,F,ok).
alter(Mode,{loom_scoped_records,{I,projects,K},NS,R}) when Mode=:="digest";Mode=:="identity";Mode=:="status";Mode=:="receipt"->
    C=element(6,R),W=maps:get(workflow,C),
    New=case Mode of
        "digest"->setelement(6,R,C#{workflow:=W#{digest:=binary:copy(<<"0">>,64)}});
        "identity"->setelement(6,R,C#{workflow:=W#{instance_id:= <<"wrong-instance">>}});
        "status"->setelement(4,R,ready);
        "receipt"->Cs=maps:map(fun(_,V)->Reply=maps:get(reply,V),V#{reply:=Reply#{workflow_id:= <<"wrong-workflow">>}} end,maps:get(commands,W)),
            setelement(6,R,C#{workflow:=W#{commands:=Cs}})
    end,{loom_scoped_records,{I,projects,K},NS,New};
alter("graph",{loom_scoped_records,{I,tasks,K},NS,R})->
    {loom_scoped_records,{I,tasks,K},NS,setelement(5,R,<<"wrong-step">>)};
alter(Mode,{loom_scoped_records,{I,executions,K},NS,R}) when Mode=:="input";Mode=:="result"->
    D=element(13,R),New=case {Mode,maps:find(intent,D)} of
        {"input",{ok,E}}->D#{intent:=E#{input_digest:=binary:copy(<<"0">>,64)}};
        {"result",{ok,_}}->case maps:find(operation_result,D) of error->D;{ok,V}->D#{operation_result:=V#{attempt_id:= <<"wrong-attempt">>}} end;
        _->D
    end,{loom_scoped_records,{I,executions,K},NS,setelement(13,R,New)};
alter("retry",{loom_scoped_records,{I,executions,K},NS,R})->
    D=element(13,R),{loom_scoped_records,{I,executions,K},NS,setelement(13,setelement(6,R,superseded),maps:remove(intent,D))};
alter("control",{loom_scoped_records,{I,capacity_controls,{command,_,_}=K},NS,{capacity_control,K,D}})->
    {loom_scoped_records,{I,capacity_controls,K},NS,{capacity_control,K,D#{digest:=binary:copy(<<"0">>,64)}}};
alter("schedule",{loom_scoped_records,{I,workflow_schedules,K},NS,{workflow_schedule,K,D}})->
    {loom_scoped_records,{I,workflow_schedules,K},NS,{workflow_schedule,K,D#{pending:=999}}};
alter("counter",{loom_scoped_records,{I,notifications,_},NS,R})->
    K= <<"notification-9007199254740991">>,{loom_scoped_records,{I,notifications,K},NS,setelement(2,R,K)};
alter("provenance",{loom_import_receipts,I,D,R})->
    {loom_import_receipts,I,D,R#{digest:=binary:copy(<<"1">>,64)}};
alter("report",{loom_scoped_records,{I,activity,K},NS,{activity,K,D}})->
    New=case maps:find(attempt_report,D) of error->D;{ok,R}->
        D#{attempt_report:=R#{history:=[H#{digest:=binary:copy(<<"0">>,64)}||H<-maps:get(history,R)]}} end,
    {loom_scoped_records,{I,activity,K},NS,{activity,K,New}};
alter(_,R)->R.
extras(I,R)->
    W=element(2,R),Meta=maps:get(workflow,element(6,R)),Context=maps:get(context,Meta),
    Scope=maps:get(scope,Context),Actor=maps:get(id,maps:get(actor,Context)),
    Template=#{schema_version=>1,command_id=><<"semantic-create">>,schedule_id=><<"semantic-schedule">>,
        definition=>maps:get(definition,Meta),input=>#{},reason=><<"fixture">>,interval_ms=>1000,
        start_at_unix_ms=>1000,timezone=><<"UTC">>,misfire=>skip,misfire_grace_ms=>0,enabled=>true},
    Set=#{schema_version=>1,command_id=><<"semantic-pause">>,schedule_id=><<"semantic-schedule">>,
        expected_revision=>1,enabled=>false,reason=><<"fixture">>},
    Trigger=#{schema_version=>1,command_id=><<"semantic-trigger">>,schedule_id=><<"semantic-schedule">>,
        expected_revision=>2,reason=><<"fixture">>},
    Schedule=#{version=>1,template=>Template,context=>Context,revision=>2,enabled=>false,
        next_due=>1000,last_sequence=>1,pending=>1,created_at_unix_ms=>1},
    OccId= <<"occ-",(h({I,Scope,<<"semantic-schedule">>,{manual,<<"semantic-trigger">>}}))/binary>>,
    Sub=#{schema_version=>1,command_id=>OccId,host_run_id=>OccId,definition=>maps:get(definition,Meta),input=>#{}},
    O=#{version=>1,occurrence_id=>OccId,schedule_id=><<"semantic-schedule">>,sequence=>1,schedule_revision=>2,
        actor_id=>Actor,context=>Context,submission=>Sub,workflow_id=>null,recorded_at_unix_ms=>1,
        kind=>manual,status=>pending,first_due_unix_ms=>null,scheduled_for_unix_ms=>null,missed_count=>0,
        trigger_command=>Trigger,reason=><<"fixture">>},
    B=#{schema_version=>1,command_id=><<"semantic-bulk">>,reason=><<"fixture">>,
        targets=>[#{workflow_id=>W,expected_revision=>maps:get(revision,Meta)}]},
    C=#{schema_version=>1,command_id=><<"semantic-capacity">>,expected_revision=>0,max_workers=>0,reason=><<"fixture">>},
    CR=C#{instance_id=>I,scope=>Scope,actor_id=>Actor,revision=>1,previous_max_workers=>4,accepted_at_unix_ms=>1},
    Values=[{workflow_schedules,{workflow_schedule,{Scope,<<"semantic-schedule">>},Schedule}},
        {schedule_occurrences,{schedule_occurrence,{{Scope,<<"semantic-schedule">>},1},O}},
        {bulk_commands,{bulk_command,h({Scope,<<"semantic-bulk">>}),#{version=>1,digest=>d(bulk_cancel,B),
            scope=>Scope,actor_id=>Actor,command=>B,created_at=>1,updated_at=>1,outcomes=>#{}}}},
        {capacity_controls,{capacity_control,{command,Scope,<<"semantic-capacity">>},
            #{version=>1,actor_id=>Actor,digest=>d(set_capacity,C),receipt=>CR}}},
        {notifications,{notification,<<"semantic-notification">>,W,undefined,completed,Actor,pending,#{},#{},1}},
        {cost_ledger,{cost_ledger_entry,<<"semantic-cost">>,#{project_id=>W,amount=>0,at=>1}}}
        |[begin
            Id=maps:get(command_id,Cmd),Rc=Cmd#{instance_id=>I,scope=>Scope,actor_id=>Actor,
                operation=>Action,revision=>Rev,enabled=>Enabled,accepted_at_unix_ms=>1},
            {schedule_commands,{schedule_command,{Scope,Id},#{version=>1,actor_id=>Actor,digest=>d(Action,Cmd),receipt=>Rc}}}
        end||{Action,Cmd,Rev,Enabled}<-[{create_schedule,Template,1,true},{set_schedule,Set,2,false},{trigger_schedule,Trigger,2,false}]]],
    Digest=binary:copy(<<"0">>,64),
    [{loom_import_receipts,I,Digest,#{schema_version=>1,instance_id=>I,scope=>Scope,digest=>Digest,
        counts=>#{},counter_floor=>0,imported_at_unix_ms=>1,backup_path=><<"fixture">>}}|
     [{loom_scoped_records,{I,K,element(2,V)},{I,K},V}||{K,V}<-Values]].
d(Type,C)->{ok,D}=loom_protocol:digest(Type,C),D.
h(V)->binary:encode_hex(crypto:hash(sha256,term_to_binary(V,[deterministic])),lowercase).
