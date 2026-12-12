%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Retire independently before expiring local identities. Never reset a namespace.
-module(loom_retirement).
-include_lib("loom_store/include/loom_store.hrl").
-export([run/4, history/4]).
run(_,O,_,_) when not is_map_key(recovery,O)->err(recovery_not_configured);
run(scope_status,O,#{scope:=Sc},_)->loom_recovery:scope_status(O,Sc);
run(scope_retire,O,C,Cmd)->
    Sc=maps:get(scope,C),Key=loom_lifecycle:digest({Sc,maps:get(actor,C),maps:get(command_id,Cmd)}),
    case loom_recovery:call(O,retire,[Sc,Key]) of
        {ok,D}->loom_store_lifecycle:put(loom_services:store(O),Sc,namespace,<<"retired">>,D),{ok,D};
        Error->Error end;
run(scope_expire,O,C,Cmd)->
    Sc=maps:get(scope,C),S=loom_services:store(O),Id=maps:get(command_id,Cmd),
    case loom_recovery:scope_status(O,Sc) of
        {ok,#{state:=retired}}->
            Result=loom_store:authorized_transaction(S,fun()->ok end,
                fun(_)->loom_authorization:check(O,lifecycle_admin,C,#{command=>Cmd}) end,
                fun(_)->case loom_store_lifecycle:get(S,Sc,expiry,Id) of
                    none->expire(S,Sc,Cmd);
                    D->{ok,D}
                end end),
            case Result of
                {ok,#{workflow_ids:=Ids}=D}->case loom_recovery:call(O,forget,[Sc,Ids]) of
                    {ok,_}->{ok,D};Error->Error end;
                Error->Error end;
        _->err(namespace_open)
    end.
expire({loom_store_pg,#{instance:=I}}=S,Sc,Cmd)->
    {ok,_,Rows}=loom_pg_tx:query(S,
        "SELECT w.payload FROM loom.workflows w WHERE w.instance_id=$1 AND w.scope=$2 AND NOT EXISTS(SELECT 1 FROM loom.workflows c WHERE c.instance_id=w.instance_id AND c.parent_workflow_id=w.workflow_id) ORDER BY w.workflow_id LIMIT $3",
        [I,loom_pg_records:encode(Sc),maps:get(limit,Cmd)]),
    Ps=[loom_pg_collections:hydrate(S,loom_pg_records:decode(B))||{B}<-Rows],
    lists:foreach(fun(P)->expire_one(S,Sc,P) end,Ps),
    Counts=loom_store_lifecycle:counts(S,Sc),
    %% The scope's durable memory goes with its last workflow.
    case maps:get(workflows,Counts) of 0->loom_memory:forget(S,Sc); _->ok end,
    D=#{schema_version=>1,state=>expired,workflow_ids=>[P#project.id||P<-Ps],remaining=>maps:get(workflows,Counts)},
    loom_store_lifecycle:put(S,Sc,expiry,maps:get(command_id,Cmd),D),{ok,D};
expire(_,_,_)->err(unsupported_profile).
expire_one({loom_store_pg,#{instance:=I}}=S,Sc,P)->
    W=loom_workflow:metadata(P),Id=P#project.id,
    require(maps:is_key(archive_digest,W)),
    #{state:=pruned}=A=loom_store_lifecycle:get(S,Sc,archive,Id),
    Es=loom_store:workflow_records(S,executions,Id),
    lists:foreach(fun(E)->retain_charge(S,Sc,E) end,Es),
    %% Keep schedule deduplication and evidence after the workflow FK is cleared.
    {ok,_,Occurrences}=loom_pg_tx:query(S,"SELECT payload FROM loom.schedule_occurrences WHERE instance_id=$1 AND workflow_id=$2",[I,Id]),
    lists:foreach(fun({B})->
        R=#schedule_occurrence{data=D}=loom_pg_records:decode(B),
        loom_store:put(S,schedule_occurrences,R#schedule_occurrence{data=D#{workflow_id=>null,expired_workflow_id=>Id}})
    end,Occurrences),
    lists:foreach(fun(Table)->{Name,_}=loom_pg_records:table(Table),
        {ok,_}=loom_pg_tx:query(S,["DELETE FROM loom.",Name," WHERE instance_id=$1 AND workflow_id=$2"],[I,Id])
    end,[stream_entries,journal_entries,usage_calls,activity,notifications,events,cost_ledger,executions,tasks]),
    loom_store:delete(S,projects,Id),
    loom_store_lifecycle:put(S,Sc,archive,Id,A#{state=>expired,activated=>false}),ok.
retain_charge(S,Sc,E)->
    Cost=loom_store_accounting:charge(E),require(is_integer(Cost)),
    Calls=loom_store:usage_calls(S,E#execution.id),
    Owner= <<"retired-",(E#execution.id)/binary>>,
    history(S,Sc,#{call_id=>Owner,microunits=>Cost,tokens=>0,
        receipt_ref=>maps:get(budget_receipt,E#execution.result,<<"zero-undispatched">>)},#{}),
    lists:foreach(fun(#usage_call{data=D})->
        history(S,Sc,(maps:get(settlement,D))#{call_id=>maps:get(call_id,D)},
            #{accounting_included=>false,charge_call_id=>Owner})
    end,Calls).
history(S,Sc,R,Meta)->
    Id=maps:get(call_id,R),Original=R#{source=><<"loom-retirement">>,unit_version=><<"microunits-v1">>},
    case loom_store_lifecycle:get(S,Sc,history,Id) of
        none->Counts=loom_store_lifecycle:account_counts(S,Sc),Policy=loom_lifecycle:policy(S,Sc),
            case maps:get(history_rows,Counts)<maps:get(max_history_rows,Policy) andalso
                    maps:get(lifecycle_rows,Counts)<maps:get(max_lifecycle_rows,Policy)-2 of
                true->loom_store_lifecycle:put(S,Sc,history,Id,maps:merge(Original#{original=>Original,activated=>true,revision=>0,corrections=>[]},Meta));
                false->error({loom_lifecycle,quota_exceeded}) end;
        #{original:=Original}->ok;
        _->error({loom_lifecycle,import_conflict})
    end.
require(true)->ok;
require(false)->error({loom_lifecycle,archive_unsettled}).
err(C)->loom_workflow:error_result(C).
