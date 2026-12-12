%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Bounded storage primitives. No authorization or external archive IO here.
-module(loom_store_lifecycle).
-include("loom_store.hrl").
-export([get/4, put/5, page/5, counts/2, bundle/2, imported/1, counter_floor/2, recovery_ready/1, scope_usage/2, account_counts/2, account_scope/1]).

get(S, Scope, Kind, Id) ->
    case loom_store:get(S,lifecycle,{Scope,Kind,Id}) of
        {ok,#lifecycle{data=D}} -> D;
        {error,not_found} -> none
    end.
put(S,Scope,Kind,Id,D) -> loom_store:put(S,lifecycle,#lifecycle{id={Scope,Kind,Id},data=D}).

page({loom_store_pg,#{instance:=I}}=S,Scope,Kind,After,Limit)
        when is_integer(Limit),Limit>0,Limit=<128 ->
    loom_store:read_transaction(S,fun()->
        {ok,_,Rows}=loom_pg_tx:query(S,
            "SELECT payload FROM loom.lifecycle WHERE instance_id=$1 AND scope=$2 AND kind=$3 AND entry_id>$4 ORDER BY entry_id LIMIT $5",
            [I,loom_pg_records:encode(Scope),atom_to_binary(Kind),After,Limit]),
        [loom_pg_records:decode(B)||{B}<-Rows]
    end);
page(S,Scope,Kind,After,Limit) when is_integer(Limit),Limit>0,Limit=<128 ->
    lists:sublist(lists:keysort(2,[R||R=#lifecycle{id={Sc,K,Id}}<-loom_store:list(S,lifecycle),
        Sc=:=Scope,K=:=Kind,Id>After]),Limit).

%% With PostgreSQL, `database_tls` is how the connection is protected: verify,
%% local (loopback without TLS) or off (a private network without TLS).
counts({loom_store_pg,#{instance:=I,pool:=#{config:=C}}}=S,Scope) ->
    loom_store:read_transaction(S,fun()->
        Sc=loom_pg_records:encode(Scope),
        {ok,_,[{Total}]}=loom_pg_tx:query(S,"SELECT count(*) FROM loom.workflows WHERE instance_id=$1 AND scope=$2",[I,Sc]),
        {ok,_,Rows}=loom_pg_tx:query(S,"SELECT kind,count(*),count(*) FILTER (WHERE active) FROM loom.lifecycle WHERE instance_id=$1 AND scope=$2 GROUP BY kind",[I,Sc]),
        K=maps:from_list([{Kind,{N,A}}||{Kind,N,A}<-Rows]),
        {_,Pruned}=maps:get(<<"archive">>,K,{0,0}),
        {History,_}=maps:get(<<"history">>,K,{0,0}),
        #{workflows=>Total,hot_workflows=>Total-Pruned,archived_workflows=>Pruned,history_rows=>History,
          lifecycle_rows=>lists:sum([N||{_,N,_}<-Rows]),database_tls=>maps:get(tls,C)}
    end);
counts(S,Scope) ->
    Total=length([P||P=#project{planning_context=#{workflow:=#{context:=#{scope:=Sc}}}}<-loom_store:list(S,projects),Sc=:=Scope]),
    Rows=[R||R=#lifecycle{id={Sc,_,_}}<-loom_store:list(S,lifecycle),Sc=:=Scope],
    Pruned=length([R||R=#lifecycle{id={_,archive,_},data=#{activated:=true}}<-Rows]),
    #{workflows=>Total,hot_workflows=>Total-Pruned,archived_workflows=>Pruned,
      history_rows=>length([R||R=#lifecycle{id={_,history,_}}<-Rows]),lifecycle_rows=>length(Rows)}.

%% One workflow export is bounded to 10,000 records and 16 MiB encoded bytes.
%% Large histories fail explicitly; a caller never receives a truncated archive.
bundle(S,Id) -> loom_store:read_transaction(S,fun()->
    {ok,P}=loom_store:get(S,projects,Id),
    Rows=[{projects,P}]++lists:append([[{T,R}||R<-records(S,T,Id)]||T<-
        [tasks,executions,events,notifications,cost_ledger,activity,usage_calls,journal_entries,stream_entries]]),
    case length(Rows)=<10000 of true->ok;false->error({loom_store,query_limit_exceeded}) end,
    Encoded=[{T,element(2,R),loom_pg_records:encode(R)}||{T,R}<-Rows],
    case lists:sum([byte_size(B)||{_,_,B}<-Encoded])=<16777216 of
        true -> Encoded;
        false -> error({loom_store,query_limit_exceeded})
    end
end).
records({loom_store_pg,#{instance:=I}}=S,T,Id) ->
    {Name,Keys}=loom_pg_records:table(T),
    Order=lists:join(",",Keys),
    {ok,_,Rows}=loom_pg_tx:query(S,["SELECT payload FROM loom.",Name,
        " WHERE instance_id=$1 AND workflow_id=$2 ORDER BY ",Order," LIMIT 10001"],[I,Id]),
    [loom_pg_collections:hydrate(S,loom_pg_records:decode(B))||{B}<-Rows];
records(S,T,Id) ->
    Attempts=[E#execution.id||E<-loom_store:workflow_records(S,executions,Id)],
    [R||R<-loom_store:list(S,T),belongs(R,Id,Attempts)].
belongs(#task{project_id=Id},Id,_)->true;
belongs(#execution{project_id=Id},Id,_)->true;
belongs(#event{project_id=Id},Id,_)->true;
belongs(#notification{project_id=Id},Id,_)->true;
belongs(#cost_ledger_entry{data=#{project_id:=Id}},Id,_)->true;
belongs(#activity{id=Id},_,Attempts)->lists:member(Id,Attempts);
belongs(#usage_call{data=#{workflow_id:=Id}},Id,_)->true;
belongs(#journal_entry{id={Id,_,_}},Id,_)->true;
belongs(#stream_entry{id={Id,_}},Id,_)->true;
belongs(_,_,_)->false.

imported({loom_store_pg,#{instance:=I}}=S) -> loom_store:read_transaction(S,fun()->
    {ok,_,[{Unknown,N}]}=loom_pg_tx:query(S,
        "SELECT coalesce(bool_or(charge IS NULL),false),coalesce(sum(charge),0)::text FROM loom.lifecycle WHERE instance_id=$1 AND kind='history' AND active",[I]),
    #{unknown=>Unknown,total=>binary_to_integer(N)}
end);
imported(S) ->
    Values=[maps:get(microunits,D)||#lifecycle{id={_,history,_},data=#{activated:=true}=D}<-loom_store:list(S,lifecycle),maps:get(accounting_included,D,true)],
    #{unknown=>lists:member(null,Values),total=>lists:sum([N||N<-Values,is_integer(N)])}.

counter_floor({loom_store_pg,#{instance:=I}}=S,N) ->
    {ok,_}=loom_pg_tx:query(S,"INSERT INTO loom.counters(instance_id,counter_key,value) VALUES($1,$2,$3) ON CONFLICT(instance_id,counter_key) DO UPDATE SET value=greatest(loom.counters.value,EXCLUDED.value)",[I,<<"sequence">>,N]),ok;
counter_floor(_,_) -> error({loom_lifecycle,unsupported_profile}).

recovery_ready({loom_store_pg,#{instance:=I}}=S) -> loom_store:read_transaction(S,fun()->
    {ok,_,[{Busy}]}=loom_pg_tx:query(S,
        "SELECT EXISTS(SELECT 1 FROM loom.workflows WHERE instance_id=$1 AND status IN ('active','cancelling','suspended','held')) OR EXISTS(SELECT 1 FROM loom.attempts WHERE instance_id=$1 AND (capacity_held OR pool_held OR reconciliation_pending))",[I]),not Busy
end);
recovery_ready(S) ->
    not lists:any(fun(P)->lists:member(P#project.status,[active,cancelling,suspended,held]) end,loom_store:list(S,projects)) andalso
    not lists:any(fun(E)->loom_store_accounting:held(E) orelse loom_store_accounting:pool_held(E) end,loom_store:list(S,executions)).


scope_usage({loom_store_pg,#{instance:=I}}=S,Scope) ->
    {ok,_,[{Unknown,Charge,Held}]}=loom_pg_tx:query(S,
        "SELECT coalesce(bool_or(a.charge_microunits IS NULL),false),coalesce(sum(a.charge_microunits),0)::text,count(*) FILTER (WHERE a.capacity_held OR a.pool_held) FROM loom.attempts a JOIN loom.workflows w ON w.instance_id=a.instance_id AND w.workflow_id=a.workflow_id WHERE a.instance_id=$1 AND w.scope=$2",[I,loom_pg_records:encode(Scope)]),
    #{native_microunits=>binary_to_integer(Charge),unknown=>Unknown,held_attempts=>Held};
scope_usage(S,Scope) ->
    Ids=[P#project.id||P=#project{planning_context=#{workflow:=#{context:=#{scope:=Sc}}}}<-loom_store:list(S,projects),Sc=:=Scope],
    Es=[E||E<-loom_store:list(S,executions),lists:member(E#execution.project_id,Ids)],
    Charges=[loom_store_accounting:charge(E)||E<-Es],
    #{native_microunits=>lists:sum([N||N<-Charges,is_integer(N)]),unknown=>lists:member(unknown,Charges),
      held_attempts=>length([E||E<-Es,loom_store_accounting:held(E) orelse loom_store_accounting:pool_held(E)])}.


account_scope(Sc)->maps:with([application,tenant],Sc).
account_counts({loom_store_pg,#{instance:=I}}=S,Sc)->loom_store:read_transaction(S,fun()->
    Account=loom_pg_records:encode(account_scope(Sc)),
    {ok,_,[{Total}]}=loom_pg_tx:query(S,"SELECT count(*) FROM loom.workflows WHERE instance_id=$1 AND account_scope=$2",[I,Account]),
    {ok,_,Rows}=loom_pg_tx:query(S,"SELECT kind,count(*),count(*) FILTER (WHERE active) FROM loom.lifecycle WHERE instance_id=$1 AND account_scope=$2 GROUP BY kind",[I,Account]),
    K=maps:from_list([{Kind,{N,A}}||{Kind,N,A}<-Rows]),
    {_,Pruned}=maps:get(<<"archive">>,K,{0,0}),{History,_}=maps:get(<<"history">>,K,{0,0}),
    #{workflows=>Total,hot_workflows=>Total-Pruned,history_rows=>History,lifecycle_rows=>lists:sum([N||{_,N,_}<-Rows])}
end);
account_counts(S,Sc)->
    Account=account_scope(Sc),
    Total=length([P||P=#project{planning_context=#{workflow:=#{context:=#{scope:=Scope}}}}<-loom_store:list(S,projects),account_scope(Scope)=:=Account]),
    Rows=[R||R=#lifecycle{id={Scope,_,_}}<-loom_store:list(S,lifecycle),account_scope(Scope)=:=Account],
    Pruned=length([R||R=#lifecycle{id={_,archive,_},data=#{activated:=true}}<-Rows]),
    #{workflows=>Total,hot_workflows=>Total-Pruned,history_rows=>length([R||R=#lifecycle{id={_,history,_}}<-Rows]),lifecycle_rows=>length(Rows)}.
