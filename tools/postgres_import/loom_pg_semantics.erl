%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Pinned native-v1 structural semantics. Host receipt authenticity is a separate gate.
-module(loom_pg_semantics).
-include_lib("loom_store/include/loom_store.hrl").
-export([record/4,provenance/4]).
record(P,I,T,R)->
    try
        floor(P,I,element(2,R)),rules(P,I,T,R)
    catch throw:{stage,_}=E->throw(E);_:_->throw({stage,invalid_semantics}) end.

rules(P,I,projects,R=#project{id=Id,status=Status})->
    W=loom_workflow:metadata(R),C=maps:get(context,W),S=maps:get(submission,W),
    valid(context,C),valid(submission,S),
    need(maps:get(instance_id,W)=:=I andalso Id=:=loom_workflow:id(I,maps:get(scope,C),maps:get(command_id,S)),identity_mismatch),
    need(maps:get(definition,W)=:=maps:get(definition,S),invalid_definition),
    digest(submission,S,maps:get(digest,W)),
    enum(Status,[active,cancelling,suspended,completed,failed,cancelled,rejected]),
    uint(maps:get(revision,W)),uint(maps:get(created_at,W)),uint(maps:get(deadline,W)),
    Expected=maps:from_list([{maps:get(id,Step),task_id(Id,maps:get(id,Step))}||Step<-maps:get(steps,maps:get(definition,W))]),
    need(Expected=:=maps:get(task_ids,W),invalid_task_graph),
    lists:foreach(fun(T)->
        A=read(P,I,tasks,T#task.id),
        need({A#task.project_id,A#task.title,A#task.dependencies,A#task.worker_type} =:=
             {Id,T#task.title,T#task.dependencies,T#task.worker_type},invalid_task_graph),
        need(Status=/=completed orelse A#task.status=:=completed,inconsistent_status)
    end,loom_workflow:tasks(R)),
    maps:foreach(fun(K,V)->need(lists:member(K,maps:values(Expected)),invalid_task_graph),task_status(V) end,maps:get(statuses,W)),
    maps:foreach(fun(K,V)->
        hex(maps:get(digest,V)),Reply=maps:get(reply,V),
        need(maps:get(workflow_id,Reply)=:=Id andalso maps:get(command_id,Reply)=:=K,receipt_binding_mismatch)
    end,maps:get(commands,W)),
    pending_retry(P,I,R,W),retry_schedule(P,I,R,W);
rules(P,I,tasks,T=#task{project_id=W,id=Id,status=S,execution_history=History,retry_policy=Policy})->
    R=read(P,I,projects,W),Meta=loom_workflow:metadata(R),
    need(maps:get(T#task.title,maps:get(task_ids,Meta))=:=Id,invalid_task_graph),
    [Expected]=[E||E<-loom_workflow:tasks(R),E#task.id=:=Id],
    need({T#task.dependencies,T#task.worker_type}=:={Expected#task.dependencies,Expected#task.worker_type},invalid_task_graph),
    task_status(S),uint(maps:get(attempts,Policy)),positive(maps:get(max_attempts,Policy)),
    need(is_list(History),invalid_history),
    lists:foreach(fun
        (#{execution_id:=EId})->E=read(P,I,executions,EId),need(E#execution.task_id=:=Id andalso E#execution.project_id=:=W,invalid_history);
        (Entry) when is_map(Entry)->ok; %% Pre-dispatch failures/gates lack attempt identity.
        ({failed,_})->ok;
        (_)->need(false,invalid_history)
    end,History);
rules(P,I,executions,#execution{id=Id,project_id=W,task_id=TId,attempt=N,status=S,result=D})->
    Project=read(P,I,projects,W),Task=read(P,I,tasks,TId),
    need(Task#task.project_id=:=W,invalid_reference),positive(N),need(is_map(D),invalid_semantics),
    enum(S,[queued,running,completed,failed,denied,cancelled,uncertain,superseded]),
    need(not lists:member(S,[queued,running]) orelse lists:member(Project#project.status,[active,cancelling]),inconsistent_status),
    case maps:find(intent,D) of
        error->need(S=/=superseded andalso not maps:is_key(retry,D) andalso not maps:is_key(retry_of,D),invalid_retry_certificate);
        {ok,Intent}->
            valid(operation,Intent),Base=loom_workflow:envelope(Project,Task,Id),
            Keys=[instance_id,scope,workflow_id,task_id,attempt_id,operation_id,operation,operation_version,deadline_unix_ms,max_output_bytes],
            need(maps:with(Keys,Intent)=:=maps:with(Keys,Base) andalso maps:get(generation,Intent)=:=N,identity_mismatch),
            digest(payload,#{schema_version=>1,value=>maps:get(input,Intent)},maps:get(input_digest,Intent)),
            lists:foreach(fun(K)->case maps:find(K,D) of error->ok;{ok,V}->result(Intent,V) end end,[operation_result,result]),
            case maps:find(retry,D) of error->need(S=/=superseded,invalid_retry_certificate);
                {ok,Proof}->Certificate=maps:get(certificate,Proof),result(Intent,Certificate),
                    need(S=:=superseded andalso maps:get(outcome,Certificate)=:=safely_retryable andalso
                        maps:is_key(receipt_ref,Certificate),invalid_retry_certificate),
                    need(maps:is_key(maps:get(command_id,Proof),maps:get(commands,loom_workflow:metadata(Project))),receipt_binding_mismatch)
            end,
            case maps:find(retry_of,D) of error->ok;{ok,Previous}->
                Old=read(P,I,executions,Previous),
                need(Old#execution.project_id=:=W andalso Old#execution.task_id=:=TId andalso Old#execution.attempt<N
                    andalso Old#execution.status=:=superseded,invalid_retry_certificate),
                OI=maps:get(intent,Old#execution.result),Cert=maps:get(certificate,maps:get(retry,Old#execution.result)),
                Expected=(maps:with([attempt_id,operation_id,generation],OI))#{receipt_ref=>maps:get(receipt_ref,Cert)},
                need(maps:get(retry_of,Intent)=:=Expected andalso maps:get(input_digest,OI)=:=maps:get(input_digest,Intent),invalid_retry_certificate)
            end
    end,
    case maps:find(budget_usage,D) of error->ok;{ok,null}->ok;{ok,V}->uint(V) end,
    lists:foreach(fun(C)->uint(maps:get(usage_microunits,C)),id(maps:get(receipt_ref,C)) end,maps:get(budget_corrections,D,[]));
rules(P,I,events,#event{id=Id,project_id=W,task_id=T,payload=D,type=Type})->
    positive(Id),need(is_atom(Type) andalso is_map(D),invalid_semantics),Project=owner(P,I,W,T),
    case maps:find(workflow_revision,D) of error->ok;{ok,Rev}->positive(Rev),
        need(Rev=<maps:get(revision,loom_workflow:metadata(Project)),invalid_revision) end;
rules(P,I,notifications,#notification{project_id=W,task_id=T,status=S})->
    owner(P,I,W,T),need(is_atom(S),invalid_semantics);
rules(P,I,cost_ledger,#cost_ledger_entry{data=D})->
    read(P,I,projects,maps:get(project_id,D)),A=maps:get(amount,D),need(is_number(A) andalso A>=0,invalid_semantics),uint(maps:get(at,D));
rules(P,I,activity,#activity{id=Id,data=D})->
    Attempt=read(P,I,executions,Id),N=maps:get(next_sequence,D),need(is_integer(N) andalso N>=1 andalso N=<1025,invalid_activity),
    Entries=maps:get(entries,D),need(length(Entries)=<64,invalid_activity),
    Seq=[maps:get(sequence,E)||E<-Entries],
    need(Seq=:=lists:reverse(lists:seq(max(1,N-length(Entries)),N-1)),invalid_activity),
    lists:foreach(fun(E)->valid(activity,maps:without([sequence,at_unix_ms,redaction],E)),uint(maps:get(at_unix_ms,E)),
        enum(maps:get(redaction,E),[applied,withheld]) end,Entries),
    reports(P,I,Attempt,D);
rules(P,I,capacity_controls,#capacity_control{id=K,data=D})->control(P,I,K,D);
rules(_,_,bulk_commands,#bulk_command{id=K,data=D})->
    Action=case D of #{version:=1}->bulk_cancel;#{version:=2,operation:=retry}->bulk_retry;_->throw({stage,unsupported_semantics}) end,
    C=maps:get(command,D),valid(Action,C),digest(Action,C,maps:get(digest,D)),id(maps:get(actor_id,D)),
    need(K=:=hash({maps:get(scope,D),maps:get(command_id,C)}),identity_mismatch),
    Targets=maps:get(targets,C),need(Targets=:=lists:sort(Targets),invalid_semantics),
    maps:foreach(fun(W,_)->need(lists:any(fun(T)->maps:get(workflow_id,T)=:=W end,Targets),invalid_reference) end,maps:get(outcomes,D));
rules(P,I,workflow_schedules,#workflow_schedule{id={Scope,Id},data=D})->
    need(maps:get(version,D)=:=1,unsupported_semantics),C=maps:get(template,D),Context=maps:get(context,D),
    valid(create_schedule,C),valid(context,Context),
    need(maps:get(scope,Context)=:=Scope andalso maps:get(schedule_id,C)=:=Id,identity_mismatch),
    positive(maps:get(revision,D)),need(is_boolean(maps:get(enabled,D)),invalid_semantics),
    uint(maps:get(last_sequence,D)),case maps:get(next_due,D) of null->need(not maps:get(enabled,D),invalid_semantics);V->uint(V) end,
    case maps:get(pending,D) of null->ok;N->
        O=read(P,I,schedule_occurrences,{{Scope,Id},N}),need(maps:get(status,O#schedule_occurrence.data)=:=pending,invalid_reference) end;
rules(P,I,schedule_commands,#schedule_command{id={Scope,Id},data=D})->
    need(maps:get(version,D)=:=1,unsupported_semantics),R=maps:get(receipt,D),
    receipt(I,Scope,Id,D,R),Action=maps:get(operation,R),enum(Action,[create_schedule,set_schedule,trigger_schedule]),
    #workflow_schedule{data=S}=read(P,I,workflow_schedules,{Scope,maps:get(schedule_id,R)}),
    need(maps:get(revision,R)=<maps:get(revision,S),invalid_revision),
    C=case Action of create_schedule->maps:get(template,S);
        set_schedule->maps:with([schema_version,command_id,schedule_id,expected_revision,enabled,reason],R);
        trigger_schedule->maps:with([schema_version,command_id,schedule_id,expected_revision,reason],R) end,
    need(maps:get(command_id,C)=:=Id,receipt_binding_mismatch),
    digest(Action,C,maps:get(digest,D));
rules(P,I,schedule_occurrences,#schedule_occurrence{id={{Scope,Id},N},data=D})->
    #workflow_schedule{data=S}=read(P,I,workflow_schedules,{Scope,Id}),
    need(maps:get(version,D)=:=1 andalso maps:get(sequence,D)=:=N andalso maps:get(schedule_id,D)=:=Id
        andalso N=<maps:get(last_sequence,S),identity_mismatch),positive(N),
    Context=maps:get(context,D),valid(context,Context),need(maps:get(scope,Context)=:=Scope,identity_mismatch),
    Identity=case maps:get(kind,D) of scheduled->{scheduled,maps:get(scheduled_for_unix_ms,D)};
        manual->C=maps:get(trigger_command,D),valid(trigger_schedule,C),{manual,maps:get(command_id,C)} end,
    Occ= <<"occ-",(hash({I,Scope,Id,Identity}))/binary>>,Sub=maps:get(submission,D),valid(submission,Sub),
    need(Occ=:=maps:get(occurrence_id,D) andalso maps:get(command_id,Sub)=:=Occ,identity_mismatch),
    Template=maps:get(template,S),
    need(maps:get(definition,Sub)=:=maps:get(definition,Template) andalso maps:get(input,Sub)=:=maps:get(input,Template)
        andalso maps:get(actor_id,D)=:=maps:get(id,maps:get(actor,Context)),identity_mismatch),
    enum(maps:get(status,D),[pending,accepted,rejected,skipped]),
    case maps:get(workflow_id,D) of null->ok;W->
        need(W=:=loom_workflow:id(I,Scope,Occ),identity_mismatch),
        R=read(P,I,projects,W),need(maps:get(submission,loom_workflow:metadata(R))=:=Sub,identity_mismatch) end.

reports(P,I,E,D)->
    case maps:find(measurement,D) of error->ok;{ok,M}->
        Base=maps:with([schema_version,status,counters],M),
        case maps:get(status,M) of
            conflict->hex(maps:get(conflicting_digest,M)),
                need(lists:any(fun(S)->loom_protocol:digest(measurement_report,Base#{status:=S})=:={ok,maps:get(digest,M)} end,
                    [reported,not_applicable,unknown]),semantic_digest_mismatch);
            _->digest(measurement_report,Base,maps:get(digest,M))
        end
    end,
    case maps:find(attempt_report,D) of error->ok;{ok,R}->
        Rev=maps:get(revision,R),need(is_integer(Rev) andalso Rev>=1 andalso Rev=<32,invalid_activity),
        History=maps:get(history,R),need([maps:get(revision,H)||H<-History]=:=lists:seq(1,Rev),invalid_revision),
        Ids=[maps:get(command_id,H)||H<-History],need(length(lists:usort(Ids))=:=Rev,receipt_binding_mismatch),
        T=read(P,I,tasks,E#execution.task_id),
        lists:foreach(fun(H)->
            Cmd=(maps:with([command_id,reason,measurements,attribution],H))#{schema_version=>1,
                workflow_id=>E#execution.project_id,step_id=>T#task.title,attempt_id=>E#execution.id,
                expected_revision=>maps:get(revision,H)-1},
            digest(attempt_report,Cmd,maps:get(digest,H)),id(maps:get(actor_id,H)),uint(maps:get(recorded_at_unix_ms,H))
        end,History),
        Effective=lists:foldl(fun(H,A)->maps:merge(A,maps:with([measurements,attribution],H)) end,
            #{attribution=>#{status=>missing,identities=>[]}},History),
        need(maps:with([measurements,attribution],R)=:=Effective,invalid_activity)
    end.

pending_retry(P,I,R,W)->
    case maps:find(pending_retry,W) of error->ok;{ok,D}->
        C=maps:get(command,D),Context=maps:get(context,D),valid(context,Context),
        Type=case maps:is_key(not_before_unix_ms,C) of true->schedule_retry;false->retry end,
        valid(Type,C),
        need(maps:get(scope,Context)=:=maps:get(scope,maps:get(context,W)) andalso maps:get(workflow_id,C)=:=R#project.id,
            identity_mismatch),
        E=read(P,I,executions,maps:get(attempt_id,D)),
        need(E#execution.project_id=:=R#project.id andalso E#execution.task_id=:=maps:get(task_id,D)
            andalso maps:get(attempt_id,C)=:=E#execution.id,invalid_reference),
        Saved=maps:get(maps:get(command_id,C),maps:get(commands,W)),digest(Type,C,maps:get(digest,Saved))
    end.

retry_schedule(P,I,R,W)->
    case maps:find(retry_schedule,W) of error->ok;{ok,S}->
        enum(maps:get(status,S),[scheduled,cancelled,started,interrupted,blocked]),
        C=maps:get(command,S),valid(schedule_retry,C),valid(context,maps:get(context,S)),
        need(maps:get(workflow_id,C)=:=R#project.id andalso maps:get(command_id,C)=:=maps:get(command_id,S)
            andalso maps:get(scope,maps:get(context,S))=:=maps:get(scope,maps:get(context,W)),identity_mismatch),
        need(maps:get(not_before_unix_ms,C)=:=maps:get(not_before_unix_ms,S),identity_mismatch),
        #execution{project_id=Owner,task_id=T}=read(P,I,executions,maps:get(attempt_id,C)),
        need(Owner=:=R#project.id andalso maps:get(maps:get(step_id,C),maps:get(task_ids,W))=:=T,invalid_reference),
        Saved=maps:get(maps:get(command_id,C),maps:get(commands,W)),digest(schedule_retry,C,maps:get(digest,Saved))
    end.
control(_,_,K,D) when K=:=local_workers;K=:=operation_budget;K=:=outstanding_operations->
    need(maps:get(version,D)=:=1,unsupported_semantics),uint(maps:get(revision,D)),
    case K of
        local_workers->N=maps:get(max_workers,D),uint(N),need(N=<1024,invalid_semantics);
        operation_budget->case maps:get(budget_microunits,D) of undefined->ok;N->uint(N) end;
        outstanding_operations->case maps:get(max_outstanding,D) of infinity->ok;N->uint(N),need(N=<1000000,invalid_semantics) end
    end;
control(P,I,{Kind,Scope,Id},D)->
    {Action,Key,Field}=case Kind of command->{set_capacity,local_workers,max_workers};
        budget_command->{set_budget,operation_budget,budget_microunits};
        outstanding_command->{set_outstanding_capacity,outstanding_operations,max_outstanding};
        _->throw({stage,unsupported_semantics}) end,
    need(maps:get(version,D)=:=1,unsupported_semantics),R=maps:get(receipt,D),receipt(I,Scope,Id,D,R),
    #capacity_control{data=Setting}=read(P,I,capacity_controls,Key),
    need(maps:get(revision,R)=:=maps:get(expected_revision,R)+1 andalso maps:get(revision,R)=<maps:get(revision,Setting),invalid_revision),
    C=maps:with([schema_version,command_id,expected_revision,reason,Field],R),digest(Action,C,maps:get(digest,D));
control(_,_,_,_)->throw({stage,unsupported_semantics}).
receipt(I,Scope,Id,D,R)->
    need(maps:get(instance_id,R)=:=I andalso maps:get(scope,R)=:=Scope andalso maps:get(command_id,R)=:=Id
        andalso maps:get(actor_id,R)=:=maps:get(actor_id,D),receipt_binding_mismatch),hex(maps:get(digest,D)).
provenance(P,I,D,R)->
    try hex(D),need(maps:get(instance_id,R)=:=I andalso maps:get(digest,R)=:=D,receipt_binding_mismatch),
        floor_value(P,I,maps:get(counter_floor,R)),need(maps:get(schema_version,R)=:=1,unsupported_semantics)
    catch throw:{stage,_}=E->throw(E);_:_->throw({stage,invalid_semantics}) end.
owner(P,I,W,undefined)->read(P,I,projects,W);
owner(P,I,W,T)->Task=read(P,I,tasks,T),need(Task#task.project_id=:=W,invalid_reference),read(P,I,projects,W).
read(P,I,T,K)->loom_pg_read:get(P,I,T,K).
result(Intent,V)->need(element(1,loom_protocol:validate_result(Intent,V))=:=ok,invalid_result_binding).
valid(T,V)->need(element(1,loom_protocol:validate(T,V))=:=ok,invalid_source_contract).
digest(T,V,D)->case loom_protocol:digest(T,V) of {ok,D}->ok;_->throw({stage,semantic_digest_mismatch}) end.
task_id(Id,Step)->{ok,H}=loom_protocol:digest(payload,#{schema_version=>1,value=>[Id,Step]}),<<"task-",H/binary>>.
hash(V)->binary:encode_hex(crypto:hash(sha256,term_to_binary(V,[deterministic])),lowercase).
hex(B)->need(is_binary(B) andalso re:run(B,"^[0-9a-f]{64}$",[{capture,none}])=:=match,invalid_digest).
id(B)->need(is_binary(B) andalso byte_size(B)>0 andalso byte_size(B)=<256,identity_mismatch).
uint(N)->need(is_integer(N) andalso N>=0 andalso N=<9007199254740991,invalid_semantics).
positive(N)->uint(N),need(N>0,invalid_semantics).
enum(V,L)->need(lists:member(V,L),unsupported_semantics).
task_status(S)->enum(S,[created,waiting_dependencies,ready,queued,running,waiting_gate,completed,failed,rejected,cancelled,uncertain]).
floor(P,I,N) when is_integer(N)->floor_value(P,I,N);
floor(P,I,B) when is_binary(B)->
    case binary:split(B,<<"-">>) of [Prefix,N] when Prefix=:= <<"execution">>;Prefix=:= <<"notification">>;Prefix=:= <<"cost">>->
        try binary_to_integer(N) of Value->floor_value(P,I,Value) catch error:badarg->throw({stage,invalid_counter}) end;
        _->ok end;
floor(_,_,_)->ok.
floor_value(P,I,N)->uint(N),
    {ok,_,[{Counter}]}=loom_pg_stage:q(P,"SELECT value FROM loom.counters WHERE instance_id=$1 AND counter_key=$2",[I,<<"sequence">>]),
    need(Counter>=N,invalid_counter).
need(B,R)->loom_pg_stage:need(B,R).
