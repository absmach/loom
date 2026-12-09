%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Frozen schema-6 backfill. Select only discovery fields from tagged v1 payloads;
%% unrelated host atoms are not loaded or interned, and payload bytes stay intact.
-module(loom_pg_pending_v6).
-export([migrate/1, project/1, attempt/1]).

migrate(P) ->
    {ok,_,_}=q(P,"LOCK TABLE loom.workflows,loom.attempts IN ACCESS EXCLUSIVE MODE",[]),
    pages(P,projects,first),pages(P,executions,first),
    {ok,_,_}=q(P,"ALTER TABLE loom.attempts ALTER COLUMN reconciliation_pending SET NOT NULL",[]),ok.
pages(P,Table,After) ->
    {Name,[Key]}=loom_pg_records:table(Table),
    {Clause,Args}=case After of first->{"",[]};
        {AfterI,AfterId}->{[" WHERE (instance_id,",Key,")>($1,$2)"],[AfterI,AfterId]} end,
    {ok,_,Rows}=q(P,["SELECT instance_id,",Key,",payload FROM loom.",Name,Clause,
        " ORDER BY instance_id,",Key," LIMIT 128"],Args),
    lists:foreach(fun({I,Id,B})->
        {Column,{Id,Value}}=case Table of
            projects->{"next_due_at_ms",project(B)};
            executions->{"reconciliation_pending",attempt(B)}
        end,
        {ok,1}=q(P,["UPDATE loom.",Name," SET ",Column,"=$3 WHERE instance_id=$1 AND ",Key,"=$2"],[I,Id,Value])
    end,Rows),
    case Rows of []->ok;_-> {I,Id,_}=lists:last(Rows),pages(P,Table,{I,Id}) end.
q(P,S,A)->loom_pg_connection:query(P,S,A).

project(B) ->
    [[<<"a">>,<<"project">>],Id,_Requested,_Status,_Created,Context]=record(B),
    W=field(Context,<<"workflow">>), Schedule=field(W,<<"retry_schedule">>),
    Due=case {field(Schedule,<<"status">>),field(Schedule,<<"not_before_unix_ms">>)} of
        {{ok,[<<"a">>,<<"scheduled">>]}, {ok,[<<"i">>,N]}} when is_integer(N),N>=-9007199254740991,N=<9007199254740991->N;
        _->null
    end,
    {binary_value(Id),Due}.
attempt(B) ->
    [[<<"a">>,<<"execution">>],Id,_W,_Task,_N,_S,_Q,_Start,_Heartbeat,_Finish,_Duration,_Output,R]=record(B),
    Check=field(R,<<"reconciliation">>),
    Pending=case {field(Check,<<"status">>),field(Check,<<"command_id">>)} of
        {{ok,[<<"a">>,<<"checking">>]}, {ok,_}}->true;
        _->false
    end,
    {binary_value(Id),Pending}.
record(B) when is_binary(B),byte_size(B)=<4194304 ->
    [<<"loom-term-v1">>,[<<"t">>,Fields]]=json:decode(B),Fields.
field(missing,_)->missing;
field({ok,V},Key)->field(V,Key);
field([<<"m">>,Pairs],Key)->
    case [V || [<<"t">>,[[<<"a">>,K],V]]<-Pairs,K=:=Key] of
        []->missing;[V]->{ok,V}
    end.
binary_value([<<"b">>,V])->base64:decode(V).
