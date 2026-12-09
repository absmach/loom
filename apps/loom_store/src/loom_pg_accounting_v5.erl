%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Frozen schema-5 backfill. Runs under the explicit migration transaction/lock.
%% Read only accounting fields from the tagged v1 envelope: unrelated host atoms
%% need not exist in the migrator VM, and no new atoms are created. Payload bytes
%% and workflow identities are never rewritten. Malformed required fields abort.
-module(loom_pg_accounting_v5).
-include("loom_store.hrl").
-export([migrate/1, projection/1]).

migrate(P) ->
    %% Block old-runtime writes throughout backfill; explicit maintenance upgrade.
    {ok,_,_}=q(P,"LOCK TABLE loom.attempts IN ACCESS EXCLUSIVE MODE",[]),
    pages(P,first),
    {ok,_,_}=q(P,"ALTER TABLE loom.attempts ALTER COLUMN capacity_held SET NOT NULL",[]),ok.

pages(P,After) ->
    {Clause,Args}=case After of first->{"",[]};
        {AfterI,AfterA}->{" WHERE (instance_id,attempt_id)>($1,$2)",[AfterI,AfterA]} end,
    {ok,_,Rows}=q(P,["SELECT instance_id,attempt_id,workflow_id,payload FROM loom.attempts",Clause,
        " ORDER BY instance_id,attempt_id LIMIT 128"],Args),
    lists:foreach(fun({I,A,W,B})->
        E=projection(B), A=E#execution.id, W=E#execution.project_id,
        Charge=case loom_store_accounting:charge(E) of unknown->null;N->N end,
        {ok,1}=q(P,"UPDATE loom.attempts SET charge_microunits=$3,capacity_held=$4 WHERE instance_id=$1 AND attempt_id=$2",
            [I,A,Charge,loom_store_accounting:held(E)]),
        {ok,_}=q(P,"INSERT INTO loom.usage_correction_refs(instance_id,attempt_id,receipt_ref) "
            "SELECT $1,$2,unnest($3::bytea[]) ON CONFLICT DO NOTHING",[I,A,loom_store_accounting:correction_refs(E)])
    end,Rows),
    case Rows of []->ok;_-> {I,A,_,_}=lists:last(Rows),pages(P,{I,A}) end.
q(P,S,A)->loom_pg_connection:query(P,S,A).

projection(B) when is_binary(B),byte_size(B)=<4194304 ->
    [<<"loom-term-v1">>,[<<"t">>,Fields]]=json:decode(B),
    [[<<"a">>,<<"execution">>],Id,W,_Task,_Attempt,S,_Q,_Start,_Heartbeat,_Finish,_Duration,_Output,R]=Fields,
    #execution{id=binary_value(Id),project_id=binary_value(W),status=status(S),result=result(R)}.

status([<<"a">>,<<"queued">>])->queued;
status([<<"a">>,<<"running">>])->running;
status([<<"a">>,<<"uncertain">>])->uncertain;
status([<<"a">>,S]) when is_binary(S)->completed.
result(R) ->
    Specs=[{budget,fun(V)->fields(V,[{reason,fun reason/1},{reserved_microunits,fun scalar/1}]) end},
        {capacity,fun(V)->fields(V,[{reserved,fun scalar/1}]) end},
        {intent,fun(_)->#{} end},{budget_usage,fun scalar/1},
        {budget_corrections,fun([<<"l">>,Cs])->
            [fields(C,[{usage_microunits,fun scalar/1},{receipt_ref,fun binary_value/1}])||C<-Cs] end}],
    fields(R,Specs).
fields([<<"m">>,Pairs],Specs) ->
    lists:foldl(fun({K,F},Acc)->
        Matches=[V || [<<"t">>,[[<<"a">>,Key],V]]<-Pairs,Key=:=atom_to_binary(K,utf8)],
        case Matches of []->Acc;[V]->Acc#{K=>F(V)} end
    end,#{},Specs).
reason([<<"a">>,<<"admitted">>])->admitted;
reason([<<"a">>,S]) when is_binary(S)->not_admitted.
scalar([<<"i">>,N]) when is_integer(N),N>=0,N=<9007199254740991->N;
scalar([<<"a">>,<<"undefined">>])->undefined;
scalar([<<"a">>,<<"null">>])->null;
scalar([<<"a">>,<<"true">>])->true;
scalar([<<"a">>,<<"false">>])->false.
binary_value([<<"b">>,V])->base64:decode(V).
