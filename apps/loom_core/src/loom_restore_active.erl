%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Operator-driven settlement of an interrupted checkpoint. Never executes work.
-module(loom_restore_active).
-include_lib("loom_store/include/loom_store.hrl").
-export([run/4]).

run(restore_preview,O,C,Cmd)->
    S=loom_services:store(O),
    loom_store:read_transaction(S,fun()->
        case target(S,C,Cmd) of
            {ok,P}->Es=attempts(S,P),
                {ok,#{schema_version=>1,workflow_id=>P#project.id,revision=>maps:get(revision,loom_workflow:metadata(P)),
                    workflow_digest=>loom_lifecycle:digest(P),status=>P#project.status,
                    attempts=>[#{attempt_id=>E#execution.id,digest=>loom_lifecycle:digest(E),status=>E#execution.status,
                        calls=>[#{call_id=>Id,settled=>maps:is_key(settlement,D)} || #usage_call{id={_,Id},data=D}<-loom_store:usage_calls(S,E#execution.id)]}||E<-Es]}};
            Error->Error
        end
    end);
run(restore_settle,O,C,Cmd)->
    Epoch=maps:get(expected_epoch,Cmd),Ref=maps:get(receipt_ref,Cmd),
    case loom_recovery:status(O) of
        {ok,#{epoch:=Epoch,state:=closed}}->
            case loom_recovery:call(O,verify_workflow,[Epoch,maps:get(workflow_id,Cmd),Ref]) of
                {ok,Proof}->settle(O,C,Cmd,Proof);
                _->err(invalid_recovery_evidence)
            end;
        _->err(recovery_required)
    end.
settle(O,C,Cmd,Proof)->
    S=loom_services:store(O),Sc=maps:get(scope,C),CommandId=maps:get(command_id,Cmd),
    loom_store:authorized_transaction(S,fun()->target(S,C,Cmd) end,
        fun(_)->loom_authorization:check(O,lifecycle_recovery,C,#{command=>Cmd,evidence=>Proof}) end,
        fun
            ({error,_}=Error)->Error;
            ({ok,P})->case loom_store_lifecycle:get(S,Sc,restore_settlement,CommandId) of
                none->
                W=loom_workflow:metadata(P),Es=attempts(S,P),
                require(lists:member(P#project.status,[active,cancelling,suspended])),
                require(maps:get(revision,W)=:=maps:get(expected_revision,Cmd)),
                require(valid(Proof,Cmd,P,Es)),
                loom_store_lifecycle:counter_floor(S,maps:get(counter_floor,Proof)),
                Ref=maps:get(receipt_ref,Cmd),
                Writes=[{executions,settle_attempt(S,C,E,Report,Ref)} || {E,Report}<-lists:zip(Es,maps:get(attempts,Proof))],
                Tasks=loom_store:workflow_records(S,tasks,P#project.id),
                Statuses=maps:map(fun(_,Status)->case loom_workflow:terminal(Status) of true->Status;false->cancelled end end,maps:get(statuses,W)),
                Closed=P#project{status=cancelled,planning_context=#{workflow=>(maps:remove(retry_schedule,W))#{recovery_settled=>Ref}}},
                Saved=loom_workflow:save(Closed,Statuses,O,restore_settled,#{receipt_ref=>Ref,epoch=>maps:get(expected_epoch,Cmd)},
                    Writes++[{tasks,T#task{status=cancelled}}||T<-Tasks,not loom_workflow:terminal(T#task.status)]),
                Result=#{schema_version=>1,workflow_id=>P#project.id,state=>settled,status=>cancelled,
                    revision=>maps:get(revision,loom_workflow:metadata(Saved)),receipt_ref=>Ref},
                loom_store_lifecycle:put(S,Sc,restore_settlement,CommandId,Result),{ok,Result};
                Result->{ok,Result}
            end
        end).
valid(#{receipt_ref:=Ref,external_writers_fenced:=true,sessions_stopped:=true,workflow_digest:=Digest,
        counter_floor:=Floor,attempts:=Reports},#{receipt_ref:=Ref},P,Es)->
    integer(Floor) andalso Digest=:=loom_lifecycle:digest(P) andalso is_list(Reports) andalso length(Reports)=:=length(Es) andalso
    lists:all(fun({E,R})->valid_attempt(E,R) end,lists:zip(Es,Reports));
valid(_,_,_,_)->false.
valid_attempt(E,#{attempt_id:=Id,digest:=Digest,outcome:=Outcome,microunits:=Cost,calls:=Calls}) ->
    Id=:=E#execution.id andalso Digest=:=loom_lifecycle:digest(E) andalso
    lists:member(Outcome,[completed,not_executed]) andalso integer(Cost) andalso
    (Outcome=/=not_executed orelse Cost=:=0) andalso
    (not is_map_key(budget_usage,E#execution.result) orelse loom_store_accounting:effective_usage(E#execution.result)=:=Cost) andalso
    is_list(Calls) andalso length(Calls)=<128 andalso lists:all(fun
        (#{call_id:=Call,microunits:=Money,tokens:=Tokens,receipt_ref:=Ref}=R)->
            map_size(R)=:=4 andalso loom_lifecycle:id(Call) andalso loom_lifecycle:id(Ref) andalso integer(Money) andalso integer(Tokens);
        (_)->false end,Calls);
valid_attempt(_,_) ->false.
settle_attempt(S,C,E,Report,Ref)->
    Existing=loom_store:usage_calls(S,E#execution.id),Rows=maps:get(calls,Report),
    require(lists:sort([Id||#usage_call{id={_,Id}}<-Existing])=:=lists:sort([maps:get(call_id,R)||R<-Rows])),
    require(Existing=:=[] orelse lists:sum([maps:get(microunits,R)||R<-Rows])=:=maps:get(budget_usage,E#execution.result,maps:get(microunits,Report))),
    lists:foreach(fun(#usage_call{id=Key,data=D})->
        Id=maps:get(call_id,D),[Row]=[R||R<-Rows,maps:get(call_id,R)=:=Id],Settlement=maps:remove(call_id,Row),
        require(not maps:is_key(settlement,D) orelse maps:get(settlement,D)=:=Settlement),
        loom_store:put(S,usage_calls,#usage_call{id=Key,data=D#{settlement=>Settlement}})
    end,Existing),
    R=maps:without([reconciliation,call_liability,call_usage_overflow],E#execution.result),
    Remote=case maps:get(remote_worker,R,none) of
        none->#{};
        RW->Session=case maps:get(runtime_session,RW,none) of none->#{};D->#{runtime_session=>D#{state=>stopped,receipt_ref=>Ref}} end,
            #{remote_worker=>maps:merge(RW#{state=>settled,cancel_requested=>true,pool_granted=>false},Session)}
    end,
    Status=case lists:member(E#execution.status,[completed,failed,cancelled,superseded,yielded]) of
        true->E#execution.status;false->case maps:get(outcome,Report) of completed->completed;not_executed->cancelled end end,
    E#execution{status=Status,finished_at=loom_clock:now_ms(),result=(maps:merge(R,Remote))#{
        recovery_settled=>#{receipt_ref=>Ref,actor_id=>maps:get(id,maps:get(actor,C))},
        budget_usage=>maps:get(budget_usage,R,maps:get(microunits,Report)),budget_receipt=>maps:get(budget_receipt,R,Ref)}}.
target(S,#{scope:=Sc},#{workflow_id:=Id})->case loom_store:get(S,projects,Id) of
    {ok,P=#project{planning_context=#{workflow:=#{context:=#{scope:=Sc}}}}}->{ok,P};_->err(not_found) end.
attempts(S,P)->Es=lists:keysort(#execution.id,loom_store:workflow_records(S,executions,P#project.id)),
    case length(Es)=<128 of true->Es;false->error({loom_store,query_limit_exceeded}) end.
integer(N)->is_integer(N) andalso N>=0 andalso N=<9007199254740991.
require(true)->ok;
require(false)->error({loom_lifecycle,invalid_recovery_evidence}).
err(C)->loom_workflow:error_result(C).
