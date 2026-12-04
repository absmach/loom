%% What a restarted instance does with a run that was active when it stopped.
%%
%%   * `reattach` (opt-in `remote.recovery`): every step is remote and every
%%     in-flight attempt is still observable; the run resumes untouched and
%%     its workers carry on. It never retries an effect.
%%   * `automatic` (the default `restart_recovery`): the run resumes when each
%%     in-flight attempt either can be watched again (a remote attempt; if its
%%     worker is gone, its lease runs out and the usual lost-worker rules
%%     apply) or is an embedded attempt the usual lost-worker rule may replace
%%     at once (a journaled step whose open entries are all safe to repeat,
%%     loom_retry:recover_lost/4), or a queued attempt never invoked, which its
%%     step takes up again. Nothing that might have happened is repeated.
%%   * otherwise, or with `restart_recovery: explicit`, the run is suspended
%%     with `restart_requires_reconciliation` (loom_workflow:recover/2).
-module(loom_remote_recovery).
-include_lib("loom_store/include/loom_store.hrl").
-export([bootstrap/2]).
bootstrap(P,O) ->
    Store=loom_services:store(O),
    Result=loom_store:authorized_transaction(Store,
        %% Every store read happens here; authorization may not read the store.
        fun()->
            {ok,Current}=loom_store:get(Store,projects,P#project.id),
            Tasks=loom_store:workflow_records(Store,tasks,P#project.id),
            Es=loom_store:workflow_records(Store,executions,P#project.id),
            {Current,plan(Current,Tasks,Es,O,loom_budget_control:limit(O))}
        end,
        fun({Current,Plan})->
            case Plan of
                {ok,_,_,_}->W=loom_workflow:metadata(Current),
                    loom_authorization:check(O,reattach,maps:get(context,W),
                        #{workflow_id=>P#project.id,definition=>maps:get(definition,W)});
                false->{error,not_reattachable}
            end
        end,
        fun({Current,Plan})->
            case Plan of
                {ok,Mode,Next,Writes}->W=loom_workflow:metadata(Current),
                    Statuses=maps:merge(maps:get(statuses,W),maps:from_list([{T#task.id,T#task.status} || T<-Next])),
                    {Event,Audit}=case Mode of
                        reattach->{workflow_reattached,#{}};
                        automatic->{workflow_recovered,#{<<"replaced_attempts">> =>
                            [E#execution.id || {executions,E}<-Writes]}}
                    end,
                    Saved=loom_workflow:save(Current,Statuses,O,Event,Audit,Writes),
                    {reattached,Saved,[{resume,T} || T<-Next],none};
                false->{error,not_reattachable}
            end
        end),
    case Result of
        {reattached,Saved,Tasks,none}->{Saved,Tasks,none};
        _->loom_workflow:recover(P,O)
    end.

%% {ok, Mode, Tasks to resume, Writes} when the run may resume without a person.
plan(P,Tasks,Es,O,Budget)->
    case eligible(reattach,P,Tasks,Es,O,Budget) of
        true->{ok,reattach,Tasks,[]};
        false->
            case eligible(automatic,P,Tasks,Es,O,Budget) of
                true->automatic(P,Tasks,Es,O);
                false->false
            end
    end.

eligible(Mode,P,Tasks,Es,O,Budget)->
    W=loom_workflow:metadata(P), D=maps:get(definition,W),
    consented(Mode,W,O) andalso
    maps:get(loop_version,W,1)=:=1 andalso
    P#project.status=:=active andalso
    not maps:is_key(stop_target,W) andalso loom_clock:now_ms()<maps:get(deadline,W) andalso
    maps:get(resume_contract,W,none)=:=loom_continuation:contract(D,O#{budget_microunits=>Budget}) andalso
    (Mode=:=automatic orelse lists:all(fun
        (#{kind:=gate})->true;
        (#{kind:=wait})->true;
        (#{kind:=child})->true;
        (#{kind:=sleep})->true;
        (#{operation:=Name,operation_version:=V})->maps:get(dispatch,maps:get({Name,V},maps:get(operations,O),#{}),execute)=:=remote
    end,maps:get(steps,D))) andalso
    length(Tasks)=:=map_size(maps:get(task_ids,W)) andalso
    lists:all(fun(T)->T#task.status=/=uncertain end,Tasks) andalso
    lists:all(fun(E)->safe(Mode,E,P,Tasks,O) end,Es) andalso
    lists:all(fun(T)->case T#task.status of
        running->length([E || E<-Es,E#execution.task_id=:=T#task.id,E#execution.status=:=running])=:=1;
        _->true end end,Tasks).

%% Both the run (pinned at submission) and the instance must allow the mode.
consented(reattach,W,O)->
    maps:get(remote_recovery,W,explicit)=:=reattach andalso
    maps:get(recovery,maps:get(remote,O,#{}),explicit)=:=reattach;
consented(automatic,W,O)->
    maps:get(restart_recovery,W,explicit)=:=automatic andalso
    maps:get(restart_recovery,O,automatic)=:=automatic.

safe(_,#execution{status=uncertain},_,_,_)->false;
%% A remote attempt is watched again. Reattachment needs it still observable;
%% automatic recovery also takes one whose worker is gone: its lapsed lease then
%% goes through the lost-worker rules, as if the instance had never stopped.
safe(Mode,E=#execution{status=running,result=#{remote_worker:=R}},P,_,_)->
    loom_remote:observable(P,E,R) orelse (Mode=:=automatic andalso not maps:get(cancel_requested,R,false));
safe(_,#execution{status=queued,result=#{remote_worker:=#{state:=admitted}}=R},_,_,_)->not maps:is_key(intent,R);
%% An embedded attempt still queued was never invoked (an attempt is marked
%% running, with its intent, first): its step is admitted again on the same attempt.
safe(automatic,#execution{status=queued,result=R},_,_,_) when not is_map_key(remote_worker,R)->not maps:is_key(intent,R);
safe(automatic,E=#execution{status=running},P,Tasks,O)->replaceable(E,P,Tasks,O)=/=false;
safe(_,#execution{status=S},_,_,_)->lists:member(S,[completed,failed,cancelled,denied,superseded,yielded]).

%% An embedded attempt died with the instance. Like a lost worker, a journaled
%% step whose open entries are all safe to repeat gets a new attempt at once.
replaceable(E=#execution{result=R},P,Tasks,O) when not is_map_key(remote_worker,R) ->
    case [T || T<-Tasks,T#task.id=:=E#execution.task_id,T#task.status=:=running] of
        [T]->case loom_retry:recover_lost(P,T,E,O) of {retry,Info}->{T,Info}; final->false end;
        _->false
    end;
replaceable(_,_,_,_)->false.

%% Remote attempts are watched again by the scheduler (loom_scheduler:attach);
%% each replaceable embedded attempt is marked replaced and its step waits to
%% retry now, exactly as loom_task records a lost worker.
automatic(P,Tasks,Es,O)->
    Replaced=[{E,Found} || E=#execution{status=running}<-Es,{_,_}=Found<-[replaceable(E,P,Tasks,O)]],
    Writes=lists:append([[{executions,E#execution{status=failed,result=(E#execution.result)#{automatic_retry=>Info}}},
        {tasks,retrying(T,Info)}] || {E,{T,Info}}<-Replaced]),
    Next=[case [Info || {E,{RT,Info}}<-Replaced,E#execution.task_id=:=T#task.id,RT#task.id=:=T#task.id] of
            [Info|_]->retrying(T,Info);
            []->T
        end || T<-Tasks],
    {ok,automatic,Next,Writes}.

retrying(T,Info)->
    T#task{status=retry_waiting,execution_history=T#task.execution_history++[#{worker_lost=>true,automatic_retry=>Info}]}.
