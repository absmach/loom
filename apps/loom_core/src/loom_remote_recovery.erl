%% Opt-in reattachment observes the same mailbox; it never retries an effect.
-module(loom_remote_recovery).
-include_lib("loom_store/include/loom_store.hrl").
-export([bootstrap/2]).
bootstrap(P,O) ->
    Store=loom_services:store(O),
    Result=loom_store:authorized_transaction(Store,
        fun()->
            {ok,Current}=loom_store:get(Store,projects,P#project.id),
            {Current,loom_store:workflow_records(Store,tasks,P#project.id),
                loom_store:workflow_records(Store,executions,P#project.id),loom_budget_control:limit(O)}
        end,
        fun({Current,Tasks,Es,Budget})->
            case eligible(Current,Tasks,Es,O,Budget) of
                true->W=loom_workflow:metadata(Current),
                    loom_authorization:check(O,reattach,maps:get(context,W),
                        #{workflow_id=>P#project.id,definition=>maps:get(definition,W)});
                false->{error,not_reattachable}
            end
        end,
        fun({Current,Tasks,Es,Budget})->
            case eligible(Current,Tasks,Es,O,Budget) of
                true->W=loom_workflow:metadata(Current),
                    Saved=loom_workflow:save(Current,maps:get(statuses,W),O,workflow_reattached,#{},[]),
                    {reattached,Saved,[{resume,T} || T<-Tasks],none};
                false->{error,not_reattachable}
            end
        end),
    case Result of
        {reattached,Saved,Tasks,none}->{Saved,Tasks,none};
        _->loom_workflow:recover(P,O)
    end.
eligible(P,Tasks,Es,O,Budget)->
    W=loom_workflow:metadata(P), D=maps:get(definition,W),
    maps:get(loop_version,W,1)=:=1 andalso
    P#project.status=:=active andalso maps:get(remote_recovery,W,explicit)=:=reattach andalso
    maps:get(recovery,maps:get(remote,O,#{}),explicit)=:=reattach andalso
    not maps:is_key(stop_target,W) andalso erlang:system_time(millisecond)<maps:get(deadline,W) andalso
    maps:get(resume_contract,W,none)=:=loom_continuation:contract(D,O#{budget_microunits=>Budget}) andalso
    lists:all(fun
        (#{kind:=gate})->true;
        (#{kind:=wait})->true;
        (#{kind:=child})->true;
        (#{kind:=sleep})->true;
        (#{operation:=Name,operation_version:=V})->maps:get(dispatch,maps:get({Name,V},maps:get(operations,O),#{}),execute)=:=remote
    end,maps:get(steps,D)) andalso
    length(Tasks)=:=map_size(maps:get(task_ids,W)) andalso
    lists:all(fun(T)->T#task.status=/=uncertain end,Tasks) andalso
    lists:all(fun(E)->safe(E,P) end,Es) andalso
    lists:all(fun(T)->case T#task.status of
        running->length([E || E<-Es,E#execution.task_id=:=T#task.id,E#execution.status=:=running])=:=1;
        _->true end end,Tasks).
safe(#execution{status=uncertain},_)->false;
safe(E=#execution{status=running,result=#{remote_worker:=R}},P)->loom_remote:observable(P,E,R);
safe(#execution{status=queued,result=#{remote_worker:=#{state:=admitted}}=R},_)->not maps:is_key(intent,R);
safe(#execution{status=S},_)->lists:member(S,[completed,failed,cancelled,denied,superseded,yielded]).
