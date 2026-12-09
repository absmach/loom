%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Offline SELECT-only reader. No instance handle, ownership or runtime callbacks.
-module(loom_pg_read).
-export([get/4]).
get(P,I,T,K)->
    {Table,Keys}=loom_pg_records:table(T),
    Where=lists:join(" AND ",[[Key,"=$",integer_to_list(N)]||{Key,N}<-lists:zip(Keys,lists:seq(2,length(Keys)+1))]),
    {ok,_,Rows}=loom_pg_stage:q(P,["SELECT payload FROM loom.",Table," WHERE instance_id=$1 AND ",Where],
        [I|loom_pg_records:key(T,K)]),
    loom_pg_stage:need(length(Rows)=:=1,invalid_reference),
    [{B}]=Rows,hydrate(P,I,loom_pg_records:decode(B)).
hydrate(P,I,R) when element(1,R)=:=task->
    case element(9,R) of
        {<<"loom.pg.collection">>,<<"history-v1">>,N}->
            Rows=children(P,I,"task_history","task_id","ordinal",element(2,R),N),
            loom_pg_stage:need([K||{K,_}<-Rows]=:=lists:seq(1,N),corrupt_projection),
            setelement(9,R,[loom_pg_records:decode(B)||{_,B}<-Rows]);
        _->R
    end;
hydrate(P,I,R) when element(1,R)=:=project->
    C=element(6,R),W=maps:get(workflow,C),
    case maps:get(commands,W,undefined) of
        {<<"loom.pg.collection">>,<<"commands-v1">>,N}->
            Rows=children(P,I,"workflow_commands","workflow_id","command_id",element(2,R),N),
            setelement(6,R,C#{workflow:=W#{commands:=maps:from_list([{K,loom_pg_records:decode(B)}||{K,B}<-Rows])}});
        _->R
    end;
hydrate(P,I,R) when element(1,R)=:=execution->
    case element(13,R) of
        {<<"loom.pg.collection">>,<<"attempt-v1">>,N}->
            Rows=children(P,I,"attempt_fields","attempt_id","field_key",element(2,R),N),
            setelement(13,R,maps:from_list([{loom_pg_records:decode(K),loom_pg_records:decode(B)}||{K,B}<-Rows]));
        _->R
    end;
hydrate(_,_,R)->R.
children(P,I,Table,Parent,Key,Id,N)->
    loom_pg_stage:need(is_integer(N) andalso N>=0 andalso N=<4000000,verification_limit),
    {Rows,Count,_}=page(P,I,Table,Parent,Key,Id,first,[],0,0,N),
    loom_pg_stage:need(Count=:=N,corrupt_projection),lists:reverse(Rows).
page(P,I,T,Parent,Key,Id,After,Acc,Count,Bytes,Max)->
    {Clause,Args}=case After of first->{"",[I,Id]};K->{[" AND ",Key,">$3"],[I,Id,K]} end,
    {ok,_,Rows}=loom_pg_stage:q(P,["SELECT ",Key,",payload FROM loom.",T," WHERE instance_id=$1 AND ",Parent,
        "=$2",Clause," ORDER BY ",Key," LIMIT 32"],Args),
    NewCount=Count+length(Rows),NewBytes=Bytes+lists:sum([byte_size(B)||{_,B}<-Rows]),
    loom_pg_stage:need(NewCount=<Max andalso NewBytes=<67108864,verification_limit),
    Next=lists:reverse(Rows,Acc),
    case length(Rows)<32 of true->{Next,NewCount,NewBytes};false->
        page(P,I,T,Parent,Key,Id,element(1,lists:last(Rows)),Next,NewCount,NewBytes,Max) end.
