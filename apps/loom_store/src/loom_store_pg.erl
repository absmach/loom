%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Instance-scoped SQL store with explicit host pool and ownership lifetime.
-module(loom_store_pg).
-include("loom_store.hrl").
-behaviour(loom_store_backend).
-export([open/2,close/1,sync/1,capabilities/0,transaction/2,read_transaction/2,
    put/3,get/3,list/2,delete/3,append_event/2,list_events/2,next_id/2,next_event_id/1,
    workflow_range/5,workflow_executions/3,workflow_finishes/6]).
%% The legacy unscoped interface must never silently select a database/instance.
-export([init/0,put/2,get/2,list/1,delete/2,append_event/1,list_events/1,next_id/1,next_event_id/0]).
-export([workflow_records/4,recovery_page/3,bounded_list/3]).
-export([held_attempts/2,build_runs/6,build_children/3,existing_runs/2]).
-export([budget_totals/2,held_count/1,correction_receipt_used/2,fold_costs/3]).
-export([usage_calls/2,token_charge/2]).
-export([workflow_attempt_timings/3]).
-export([workflow_scope_matches/3,workflow_query_range/5,workflow_query_page/5,workflow_query_finishes/6,workflow_query_executions/3]).
-export([workflow_projects/2,workflow_events/2,discovery_runs/3,discovery_events/2]).
-export([stream_page/4,stream_stats/2,memory_page/7,memory_expired/3,memory_forget/2]).
-export([active_run_ids/1,due_retries/3,due_runs/4,reconciliation_page/3,due_notifications/4,journal_entries/3,remote_page/4,remote_held_count/1,pool_attempts/3,runtime_binding/2]).

open(Id,Pool) when is_binary(Id),byte_size(Id)>0,byte_size(Id)=<256 ->
    case loom_pg_tx:active() of true->error({postgres,incompatible_transaction});false->ok end,
    case loom_pg_owner:start(Id,Pool) of
        {ok,P}->{ok,loom_pg_owner:handle(P)};
        Error->Error
    end;
open(_,_) -> {error,invalid_instance_id}.
close({?MODULE,#{owner:=P}})->loom_pg_owner:stop(P).
capabilities()->#{conditional_commit=>true,durable=>true,acknowledgement=>postgres_commit,schema_version=>21}.
transaction(H,F)->loom_pg_tx:run(H,write,F).
read_transaction(H,F)->loom_pg_tx:run(H,read,F).
sync(H)->case loom_pg_tx:active() of
    true->error({postgres,sync_inside_transaction});
    false->read_transaction(H,fun()->ok end)
end.

put(H,Table,Record) -> transaction(H,fun()->
    ok=loom_pg_tx:writable(H),
    {Name,Keys}=loom_pg_records:table(Table),
    {Cols,Values}=loom_pg_records:row(H,Table,Record),
    {QueryCols,QueryValues}=case Table of
        T when T=:=projects;T=:=executions -> {["query_payload"],[loom_store_query:encode(Record)]};
        _ -> {[],[]}
    end,
    Columns=["instance_id"|Cols]++["payload"]++QueryCols,
    {Parent,Collection}=loom_pg_collections:split(Record),
    Params=[instance(H)|Values]++[loom_pg_records:encode(Parent)]++QueryValues,
    Updates=[[C,"=EXCLUDED.",C] || C<-Columns,not lists:member(C,["instance_id"|Keys])],
    Sql=["INSERT INTO loom.",Name," (",join(Columns),") VALUES (",slots(length(Params)),") ON CONFLICT (",
        join(["instance_id"|Keys]),") DO UPDATE SET ",join(Updates)],
    {ok,1}=loom_pg_tx:query(H,Sql,Params),
    ok=loom_pg_collections:save(H,instance(H),Collection),
    case Table of executions -> sync_correction_refs(H,Record); _ -> ok end,
    raise_floor(H,loom_pg_records:floor(Table,Record)),ok
end).
get(H,T,Id) -> read_transaction(H,fun()->
    {Name,Keys}=loom_pg_records:table(T),
    {ok,_,Rows}=loom_pg_tx:query(H,["SELECT payload FROM loom.",Name," WHERE instance_id=$1 AND ",where(Keys,2)],
        [instance(H)|loom_pg_records:key(T,Id)]),
    case Rows of []->{error,not_found};[{B}]->{ok,decode(H,B)} end
end).
list(H,T) -> read_transaction(H,fun()->
    {Name,Keys}=loom_pg_records:table(T),
    rows(H,["SELECT payload FROM loom.",Name," WHERE instance_id=$1 ORDER BY ",join(Keys)],[instance(H)])
end).
delete(H,T,Id) -> transaction(H,fun()->
    ok=loom_pg_tx:writable(H),{Name,Keys}=loom_pg_records:table(T),
    {ok,_}=loom_pg_tx:query(H,["DELETE FROM loom.",Name," WHERE instance_id=$1 AND ",where(Keys,2)],
        [instance(H)|loom_pg_records:key(T,Id)]),ok
end).
append_event(H,E)->put(H,events,E).
list_events(H,Workflow)->read_transaction(H,fun()->
    rows(H,"SELECT payload FROM loom.events WHERE instance_id=$1 AND workflow_id=$2 ORDER BY event_id",[instance(H),Workflow])
end).
next_id(H,Prefix)->iolist_to_binary(io_lib:format("~s-~b",[Prefix,next_event_id(H)])).
next_event_id(H)->transaction(H,fun()->
    ok=loom_pg_tx:writable(H),
    {ok,1,_,[{N}]}=loom_pg_tx:query(H,"INSERT INTO loom.counters(instance_id,counter_key,value) VALUES ($1,$2,1) "
        "ON CONFLICT (instance_id,counter_key) DO UPDATE SET value=loom.counters.value+1 RETURNING value",[instance(H),<<"sequence">>]),N
end).
raise_floor(_,0)->ok;
raise_floor(H,N)->
    {ok,_}=loom_pg_tx:query(H,"INSERT INTO loom.counters(instance_id,counter_key,value) VALUES ($1,$2,$3) "
        "ON CONFLICT (instance_id,counter_key) DO UPDATE SET value=greatest(loom.counters.value,EXCLUDED.value)",
        [instance(H),<<"sequence">>,N]),ok.

%% These statements return exact scalar totals, not truncated attempt cohorts.
%% Numeric SUM is returned as decimal text to avoid bigint overflow/float rounding.
budget_totals(H,Id)->read_transaction(H,fun()->
    {ok,_,[{Unknown,Global,Local}]}=loom_pg_tx:query(H,
        tree_sql() ++ "SELECT coalesce(bool_or(charge_microunits IS NULL),false),"
        "coalesce(sum(charge_microunits),0)::text,"
        "coalesce(sum(charge_microunits) FILTER (WHERE workflow_id IN (SELECT workflow_id FROM tree)),0)::text "
        "FROM loom.attempts WHERE instance_id=$1",[instance(H),Id]),
    #{unknown=>Unknown,global=>binary_to_integer(Global),workflow=>binary_to_integer(Local)}
end).
tree_sql() -> "WITH RECURSIVE tree(workflow_id) AS (SELECT workflow_id FROM loom.workflows "
    "WHERE instance_id=$1 AND workflow_id=$2 UNION SELECT w.workflow_id FROM loom.workflows w "
    "JOIN tree t ON w.parent_workflow_id=t.workflow_id WHERE w.instance_id=$1) ".
usage_calls(H, Id) -> read_transaction(H, fun() -> rows(H,
    "SELECT payload FROM loom.usage_calls WHERE instance_id=$1 AND attempt_id=$2 ORDER BY call_id LIMIT 129",
    [instance(H),Id]) end).
token_charge(H, Id) -> read_transaction(H, fun() ->
    {ok,_,[{N}]}=loom_pg_tx:query(H,tree_sql() ++
        "SELECT coalesce(sum(token_charge),0)::text FROM loom.usage_calls WHERE instance_id=$1 "
        "AND workflow_id IN (SELECT workflow_id FROM tree)",[instance(H),Id]),binary_to_integer(N)
end).
held_count(H)->read_transaction(H,fun()->
    {ok,_,[{N}]}=loom_pg_tx:query(H,
        "SELECT count(*) FROM loom.attempts WHERE instance_id=$1 AND capacity_held",[instance(H)]),N
end).
correction_receipt_used(H,Ref)->read_transaction(H,fun()->
    {ok,_,[{Used}]}=loom_pg_tx:query(H,
        "SELECT EXISTS(SELECT 1 FROM loom.usage_correction_refs WHERE instance_id=$1 AND receipt_ref=$2)",
        [instance(H),Ref]),Used
end).
sync_correction_refs(H,E)->
    Id=element(2,E),Refs=loom_store_accounting:correction_refs(E),
    {ok,_}=loom_pg_tx:query(H,
        "DELETE FROM loom.usage_correction_refs WHERE instance_id=$1 AND attempt_id=$2 AND NOT (receipt_ref=ANY($3::bytea[]))",
        [instance(H),Id,Refs]),
    {ok,_}=loom_pg_tx:query(H,
        "INSERT INTO loom.usage_correction_refs(instance_id,attempt_id,receipt_ref) "
        "SELECT $1,$2,unnest($3::bytea[]) ON CONFLICT DO NOTHING",[instance(H),Id,Refs]),ok.
fold_costs(H,F,A)->read_transaction(H,fun()->fold_cost_pages(H,F,A,first) end).
fold_cost_pages(H,F,A,After)->
    {Clause,Args}=case After of first->{"",[instance(H)]};
        Id->{" AND entry_id>$2",[instance(H),Id]} end,
    {ok,_,Rows}=loom_pg_tx:query(H,["SELECT entry_id,payload FROM loom.cost_ledger WHERE instance_id=$1",
        Clause," ORDER BY entry_id LIMIT 128"],Args),
    Next=lists:foldl(fun({_,B},Acc)->F(loom_pg_records:decode(B),Acc) end,A,Rows),
    case Rows of []->Next; _->fold_cost_pages(H,F,Next,element(1,lists:last(Rows))) end.

due_retries(H,Now,Limit) when is_integer(Now),is_integer(Limit),Limit>0,Limit=<1000 -> read_transaction(H,fun()->
    rows(H,"SELECT payload FROM loom.workflows WHERE instance_id=$1 AND next_due_at_ms <= $2 AND status <> 'held' "
        "ORDER BY next_due_at_ms,workflow_id LIMIT $3",[instance(H),Now,Limit])
end).
due_runs(H,Status,Now,Limit) when is_atom(Status),is_integer(Now),is_integer(Limit),Limit>0,Limit=<1000 -> read_transaction(H,fun()->
    rows(H,"SELECT payload FROM loom.workflows WHERE instance_id=$1 AND next_due_at_ms <= $2 AND status = $3 "
        "ORDER BY next_due_at_ms,workflow_id LIMIT $4",[instance(H),Now,atom_to_binary(Status),Limit])
end).
stream_page(H,WorkflowId,After,Limit) -> read_transaction(H,fun()->
    rows(H,"SELECT payload FROM loom.stream_entries WHERE instance_id=$1 AND workflow_id=$2 AND sequence>$3 "
        "ORDER BY sequence LIMIT $4",[instance(H),WorkflowId,After,Limit])
end).
stream_stats(H,WorkflowId) -> read_transaction(H,fun()->
    {ok,_,[{Count,Last,Bytes}]}=loom_pg_tx:query(H,"SELECT count(*),coalesce(max(sequence),0),coalesce(sum(octet_length(payload)),0)::bigint "
        "FROM loom.stream_entries WHERE instance_id=$1 AND workflow_id=$2",[instance(H),WorkflowId]),
    {Count,Last,Bytes}
end).
%% Keys of one store after `After` that start with `Prefix`, in key order (C
%% collation, as binaries compare), skipping the store's counter row ('').
memory_page(H,Scope,Store,Prefix,After,Limit,Now) -> read_transaction(H,fun()->
    rows(H,"SELECT payload FROM loom.memory_entries WHERE instance_id=$1 AND scope=$2 AND store=$3 "
        "AND memory_key > $4 AND starts_with(memory_key,$5) AND (expires_at_ms IS NULL OR expires_at_ms > $7) "
        "ORDER BY memory_key LIMIT $6",
        [instance(H),loom_pg_records:encode(Scope),Store,After,Prefix,Limit,Now])
end).
memory_expired(H,Now,Limit) -> read_transaction(H,fun()->
    rows(H,"SELECT payload FROM loom.memory_entries WHERE instance_id=$1 AND expires_at_ms <= $2 "
        "ORDER BY expires_at_ms LIMIT $3",[instance(H),Now,Limit])
end).
%% Every store of a scope (its expiry): values and counters.
memory_forget(H,Scope) -> transaction(H,fun()->
    ok=loom_pg_tx:writable(H),
    {ok,N}=loom_pg_tx:query(H,"DELETE FROM loom.memory_entries WHERE instance_id=$1 AND scope=$2",
        [instance(H),loom_pg_records:encode(Scope)]),N
end).
journal_entries(H,WorkflowId,TaskId) -> read_transaction(H,fun()->
    rows(H,"SELECT payload FROM loom.journal_entries WHERE instance_id=$1 AND workflow_id=$2 AND task_id=$3 "
        "ORDER BY entry_key LIMIT 257",[instance(H),WorkflowId,TaskId])
end).
active_run_ids(H) -> read_transaction(H,fun()->
    {ok,_,Rows}=loom_pg_tx:query(H,"SELECT workflow_id FROM loom.workflows WHERE instance_id=$1 AND status IN ('active','cancelling')",[instance(H)]),
    [Id||{Id}<-Rows]
end).
due_notifications(H,Internal,Now,Limit) when is_boolean(Internal),is_integer(Limit),Limit>0,Limit=<1000 -> read_transaction(H,fun()->
    rows(H,"SELECT payload FROM loom.notifications WHERE instance_id=$1 AND internal=$2 AND due_at_ms<=$3 "
        "ORDER BY due_at_ms,notification_id LIMIT $4",[instance(H),Internal,Now,Limit])
end).
reconciliation_page(H,After,Limit) when is_integer(Limit),Limit>0,Limit=<1000 -> read_transaction(H,fun()->
    {Clause,Args}=case After of first->{"",[instance(H),Limit+1]};
        Id when is_binary(Id)->{" AND attempt_id>$3",[instance(H),Limit+1,Id]} end,
    Rows=rows(H,["SELECT payload FROM loom.attempts WHERE instance_id=$1 AND reconciliation_pending",
        Clause," ORDER BY attempt_id LIMIT $2"],Args),
    Page=lists:sublist(Rows,Limit),
    {Page,case length(Rows)>Limit of true->element(2,lists:last(Page));false->done end}
end).

bounded_list(H,Table,Limit)->read_transaction(H,fun()->
    {Name,Keys}=loom_pg_records:table(Table),
    bounded(H,["SELECT payload FROM loom.",Name," WHERE instance_id=$1 ORDER BY ",join(Keys)," LIMIT $2"],
        [instance(H),Limit+1],Limit)
end).

workflow_records(H,Table,Id,Limit) when Table=:=tasks;Table=:=executions -> read_transaction(H,fun()->
    {Name,[Key]}=loom_pg_records:table(Table),
    bounded(H,["SELECT payload FROM loom.",Name," WHERE instance_id=$1 AND workflow_id=$2 ORDER BY ",Key," LIMIT $3"],
        [instance(H),Id,Limit+1],Limit)
end).

recovery_page(H,After,Limit) when is_integer(Limit),Limit>0,Limit=<1000 -> read_transaction(H,fun()->
    {Clause,Args}=case After of
        first->{"",[instance(H),Limit+1]};
        Id when is_binary(Id)->{" AND workflow_id > $3",[instance(H),Limit+1,Id]}
    end,
    Rows=rows(H,["SELECT payload FROM loom.workflows WHERE instance_id=$1 AND status IN ('active','cancelling')",
        Clause," ORDER BY workflow_id LIMIT $2"],Args),
    Page=lists:sublist(Rows,Limit),
    {Page,case length(Rows)>Limit of true->element(2,lists:last(Page));false->done end}
end).

workflow_range(H,Scope,From,Before,Limit)->read_transaction(H,fun()->
    bounded(H,"SELECT payload FROM loom.workflows WHERE instance_id=$1 AND scope=$2 AND created_at_ms >= $3 "
        "AND created_at_ms < $4 ORDER BY created_at_ms DESC,workflow_id DESC LIMIT $5",
        [instance(H),loom_pg_records:encode(Scope),From,Before,Limit+1],Limit)
end).
workflow_query_range(H,Scope,From,Before,Limit)->read_transaction(H,fun()->
    query_bounded(H,"SELECT coalesce(query_payload,payload) FROM loom.workflows WHERE instance_id=$1 AND scope=$2 AND created_at_ms >= $3 "
        "AND created_at_ms < $4 ORDER BY created_at_ms DESC,workflow_id DESC LIMIT $5",
        [instance(H),loom_pg_records:encode(Scope),From,Before,Limit+1],Limit)
end).
workflow_query_page(H,Scope,From,{At,Id},Limit)->read_transaction(H,fun()->
    query_bounded(H,"SELECT coalesce(query_payload,payload) FROM loom.workflows WHERE instance_id=$1 AND scope=$2 AND created_at_ms >= $3 "
        "AND (created_at_ms,workflow_id) < ($4,$5) ORDER BY created_at_ms DESC,workflow_id DESC LIMIT $6",
        [instance(H),loom_pg_records:encode(Scope),From,At,Id,Limit],Limit)
end).
held_attempts(H,Status) when Status=:=queued;Status=:=uncertain->read_transaction(H,fun()->
    rows(H,"SELECT payload FROM loom.attempts WHERE instance_id=$1 AND capacity_held AND status=$2",[instance(H),atom_to_binary(Status)])
end).
%% Bad-deploy recovery (loom_store:build_runs/6, build_children/3), from columns
%% alone, starting at the build's own attempts (attempts_worker_build).
build_runs(H,Scope,Build,Statuses,After,Limit)->read_transaction(H,fun()->
    {Clause,Args}=case After of first->{"",[]};{At,Id}->{" AND (w.created_at_ms,w.workflow_id)<($6,$7)",[At,Id]} end,
    {ok,_,Rows}=loom_pg_tx:query(H,["WITH RECURSIVE up(workflow_id,parent) AS ("
        "SELECT w.workflow_id,w.parent_workflow_id FROM loom.workflows w WHERE w.instance_id=$1 AND w.scope=$3 "
        "AND w.workflow_id IN (SELECT a.workflow_id FROM loom.attempts a WHERE a.instance_id=$1 AND a.worker_build=$2) "
        "UNION SELECT w.workflow_id,w.parent_workflow_id FROM up u JOIN loom.workflows w "
        "ON w.instance_id=$1 AND w.workflow_id=u.parent) "
        "SELECT w.created_at_ms,w.workflow_id FROM up u JOIN loom.workflows w ON w.instance_id=$1 AND w.workflow_id=u.workflow_id "
        "WHERE u.parent IS NULL AND w.scope=$3 AND w.status=ANY($4::text[]) AND NOT w.archived AND w.created_at_ms IS NOT NULL",
        Clause," ORDER BY w.created_at_ms DESC,w.workflow_id DESC LIMIT $5"],
        [instance(H),Build,loom_pg_records:encode(Scope),[atom_to_binary(S)||S<-Statuses],Limit|Args]),Rows
end).
build_children(H,Id,Build)->read_transaction(H,fun()->
    {ok,_,Rows}=loom_pg_tx:query(H,"WITH RECURSIVE down(top,workflow_id) AS ("
        "SELECT workflow_id,workflow_id FROM loom.workflows WHERE instance_id=$1 AND parent_workflow_id=$2 "
        "UNION SELECT d.top,w.workflow_id FROM down d JOIN loom.workflows w ON w.instance_id=$1 AND w.parent_workflow_id=d.workflow_id) "
        "SELECT DISTINCT d.top FROM down d JOIN loom.attempts a ON a.instance_id=$1 AND a.worker_build=$3 "
        "AND a.workflow_id=d.workflow_id ORDER BY d.top",[instance(H),Id,Build]),[Top||{Top}<-Rows]
end).
existing_runs(H,Ids)->read_transaction(H,fun()->
    {ok,_,Rows}=loom_pg_tx:query(H,"SELECT workflow_id FROM loom.workflows WHERE instance_id=$1 "
        "AND workflow_id=ANY($2::bytea[]) ORDER BY workflow_id",[instance(H),Ids]),[Id||{Id}<-Rows]
end).
workflow_projects(H,Ids)->read_transaction(H,fun()->
    rows(H,"SELECT payload FROM loom.workflows WHERE instance_id=$1 AND workflow_id=ANY($2::bytea[])",[instance(H),Ids])
end).
workflow_events(H,Ids)->read_transaction(H,fun()->
    loom_store:group_events(rows(H,"SELECT payload FROM loom.events WHERE instance_id=$1 "
        "AND workflow_id=ANY($2::bytea[]) ORDER BY workflow_id,event_id",[instance(H),Ids]))
end).
%% Discovery (loom_store:discovery_runs/3, discovery_events/2) from columns
%% alone: runs are never decoded and events only for the requested page.
discovery_runs(H,Scope,Limit)->read_transaction(H,fun()->
    {ok,_,Rows}=loom_pg_tx:query(H,"SELECT workflow_id,coalesce(name,''::bytea),archived,history_floor>0,retry_scheduled "
        "FROM loom.workflows WHERE instance_id=$1 AND scope=$2 AND created_at_ms >= 0 "
        "ORDER BY created_at_ms DESC,workflow_id DESC LIMIT $3",[instance(H),loom_pg_records:encode(Scope),Limit+1]),
    case length(Rows)>Limit of
        true->{error,query_limit_exceeded};
        false->{ok,[#{id=>Id,name=>Name,archived=>A,truncated=>T,scheduled=>S}||{Id,Name,A,T,S}<-Rows]}
    end
end).
discovery_events(H,#{runs:=Runs,matched:=Matched,truncated:=Truncated,type:=Type,search:=Search,
        offset:=Offset,limit:=Limit,budget:=Budget})->read_transaction(H,fun()->
    %% Events without a run revision (capacity notes, recovery failures, a task
    %% status written outside a transition) store their event ID as sequence.
    %% Rows where the two are equal are read to tell which are which; the types
    %% named here are never revision events.
    {ok,_,Unsure}=loom_pg_tx:query(H,"SELECT payload FROM loom.events WHERE instance_id=$1 AND workflow_id=ANY($2::bytea[]) "
        "AND sequence=event_id AND event_type<>ALL($3::text[]) LIMIT $4",
        [instance(H),Runs,[<<"capacity_granted">>,<<"capacity_queued">>,<<"project_reconciliation_failed">>],Budget+1]),
    case length(Unsure)>Budget of
        true->{error,query_limit_exceeded};
        false->
            Revisions=[Id||{B}<-Unsure,#event{id=Id,payload=#{workflow_revision:=_}}<-[decode(H,B)]],
            Feed="FROM loom.events WHERE instance_id=$1 AND workflow_id=ANY($2::bytea[]) "
                "AND (sequence<>event_id OR event_id=ANY($3::bigint[]))",
            Match="($4::text='' OR event_type=$4::text) AND (workflow_id=ANY($5::bytea[]) OR strpos(lower(event_type),$6::text)>0)",
            Args=[instance(H),Runs,Revisions,Type,Matched,Search],
            {ok,_,[{Total,Digest,Expired}]}=loom_pg_tx:query(H,
                %% The digest is the matching set's count, ID sum and two sums of
                %% 64-bit ID hashes (one over truncated runs): constant memory,
                %% unlike an aggregate of every ID.
                ["SELECT count(*) FILTER (WHERE m),concat_ws(':',count(*) FILTER (WHERE m),sum(event_id) FILTER (WHERE m),"
                 "sum(hashint8extended(event_id,7)::numeric) FILTER (WHERE m),sum(hashint8extended(event_id,11)::numeric) FILTER (WHERE m AND t)),"
                 "count(DISTINCT workflow_id) FILTER (WHERE t) "
                 "FROM (SELECT event_id,workflow_id,",Match," AS m,workflow_id=ANY($7::bytea[]) AS t ",Feed,") AS feed"],
                Args++[Truncated]),
            Page=rows(H,["SELECT payload ",Feed," AND ",Match,
                " ORDER BY at_ms DESC NULLS LAST,workflow_id,sequence DESC,event_id DESC OFFSET $7 LIMIT $8"],
                Args++[Offset,Limit]),
            {ok,#{total=>Total,digest=>Digest,expired=>Expired,events=>Page}}
    end
end).
workflow_scope_matches(H,Scope,Ids)->read_transaction(H,fun()->
    Unique=lists:usort(Ids),
    {ok,_,[{N}]}=loom_pg_tx:query(H,
        "SELECT count(*) FROM loom.workflows WHERE instance_id=$1 AND scope=$2 AND workflow_id=ANY($3::bytea[])",
        [instance(H),loom_pg_records:encode(Scope),Unique]),
    N=:=length(Unique)
end).
workflow_executions(H,Ids,Limit)->read_transaction(H,fun()->
    bounded(H,"SELECT payload FROM loom.attempts WHERE instance_id=$1 AND workflow_id=ANY($2::bytea[]) "
        "ORDER BY workflow_id,attempt_id LIMIT $3",[instance(H),lists:usort(Ids),Limit+1],Limit)
end).
workflow_finishes(H,Scope,Statuses,From,Before,Limit)->read_transaction(H,fun()->
    %% Unknown finish times participate in the cohort, just as the native index.
    bounded(H,"SELECT payload FROM loom.workflows WHERE instance_id=$1 AND scope=$2 AND status=ANY($3::text[]) "
        "AND ((finished_at_ms >= $4 AND finished_at_ms < $5) OR finished_at_ms IS NULL) "
        "ORDER BY status COLLATE \"C\",finished_at_ms ASC NULLS LAST,workflow_id LIMIT $6",
        [instance(H),loom_pg_records:encode(Scope),[atom_to_binary(S)||S<-lists:usort(Statuses)],From,Before,Limit+1],Limit)
end).
workflow_attempt_timings(H,Ids,Limit)->read_transaction(H,fun()->
    %% Query projections predating this API omit timestamps. Read bounded parent
    %% records without hydrating their potentially large operation-field children.
    Sql="SELECT payload FROM loom.attempts WHERE instance_id=$1 AND workflow_id=ANY($2::bytea[]) "
        "ORDER BY workflow_id,attempt_id LIMIT $3",
    Args=[instance(H),lists:usort(Ids),Limit+1],
    {ok,_,[{Count,Bytes}]}=loom_pg_tx:query(H,
        ["SELECT count(*),coalesce(sum(octet_length(value)),0)::bigint FROM (",Sql,
            ") AS timing_rows(value)"],Args),
    case Count>Limit orelse Bytes>64*1024*1024 of
        true->{error,query_limit_exceeded};
        false->
            {ok,_,Rows}=loom_pg_tx:query(H,Sql,Args),
            {ok,[begin E=loom_pg_records:decode(B), E#execution{output= <<>>,result=#{}} end||{B}<-Rows]}
    end
end).
workflow_query_executions(H,Ids,Limit)->read_transaction(H,fun()->
    query_bounded(H,"SELECT coalesce(query_payload,payload) FROM loom.attempts WHERE instance_id=$1 AND workflow_id=ANY($2::bytea[]) "
        "ORDER BY workflow_id,attempt_id LIMIT $3",[instance(H),lists:usort(Ids),Limit+1],Limit)
end).
workflow_query_finishes(H,Scope,Statuses,From,Before,Limit)->read_transaction(H,fun()->
    %% Unknown finish times participate in the cohort, just as the native index.
    query_bounded(H,"SELECT coalesce(query_payload,payload) FROM loom.workflows WHERE instance_id=$1 AND scope=$2 AND status=ANY($3::text[]) "
        "AND ((finished_at_ms >= $4 AND finished_at_ms < $5) OR finished_at_ms IS NULL) "
        "ORDER BY status COLLATE \"C\",finished_at_ms ASC NULLS LAST,workflow_id LIMIT $6",
        [instance(H),loom_pg_records:encode(Scope),[atom_to_binary(S)||S<-lists:usort(Statuses)],From,Before,Limit+1],Limit)
end).
query_bounded(H,Sql,Args,Limit) when is_integer(Limit),Limit>=0,Limit=<200000 ->
    %% Bound transfer before materializing any payloads. Count and data share the
    %% enclosing repeatable-read snapshot, including imported full-record rows.
    {ok,_,[{Count,Bytes}]}=loom_pg_tx:query(H,
        ["SELECT count(*),coalesce(sum(octet_length(value)),0)::bigint FROM (",Sql,
            ") AS query_rows(value)"],Args),
    case Count>Limit orelse Bytes>64*1024*1024 of
        true->{error,query_limit_exceeded};
        false->
            {ok,_,Rows}=loom_pg_tx:query(H,Sql,Args),
            {ok,[loom_pg_collections:hydrate(H,loom_store_query:decode(B))||{B}<-Rows]}
    end.

bounded(H,Sql,Args,Limit) when is_integer(Limit),Limit>=0,Limit=<200000 ->
    R=rows(H,Sql,Args),case length(R)>Limit of true->{error,query_limit_exceeded};false->{ok,R} end.
rows(H,Sql,Args)->{ok,_,Rows}=loom_pg_tx:query(H,Sql,Args),[decode(H,B)||{B}<-Rows].
decode(H,B)->loom_pg_collections:hydrate(H,loom_pg_records:decode(B)).
instance({?MODULE,#{instance:=I}})->I.
join(Items)->lists:join(",",Items).
slots(N)->join([["$",integer_to_list(I)]||I<-lists:seq(1,N)]).
where(Keys,N)->lists:join(" AND ",[[K,"=$",integer_to_list(I)]||{K,I}<-lists:zip(Keys,lists:seq(N,N+length(Keys)-1))]).

init()->legacy(). put(_,_)->legacy(). get(_,_)->legacy(). list(_)->legacy().
delete(_,_)->legacy(). append_event(_)->legacy(). list_events(_)->legacy().
next_id(_)->legacy(). next_event_id()->legacy().
legacy()->error({postgres,explicit_instance_required}).

remote_held_count(H)->read_transaction(H,fun()->
    {ok,_,[{N}]}=loom_pg_tx:query(H,"SELECT count(*) FROM loom.attempts WHERE instance_id=$1 AND remote_worker AND capacity_held",[instance(H)]),N
end).
remote_page(H,Scope,After,Limit) when is_integer(Limit),Limit>0,Limit=<64 -> read_transaction(H,fun()->
    rows(H,"SELECT a.payload FROM loom.attempts a JOIN loom.workflows w ON w.instance_id=a.instance_id AND w.workflow_id=a.workflow_id "
        "WHERE a.instance_id=$1 AND w.scope=$2 AND w.status='active' AND a.remote_worker AND a.status='running' AND a.attempt_id>$3 "
        "ORDER BY a.attempt_id LIMIT $4",[instance(H),loom_pg_records:encode(Scope),After,Limit])
end).

pool_attempts(H,N,L) when is_integer(L),L>0,L=<1024 -> read_transaction(H,fun()->
    Rows=rows(H,"SELECT payload FROM loom.attempts WHERE instance_id=$1 AND pool_name=$2 AND (pool_pending OR pool_held) ORDER BY attempt_id LIMIT $3",[instance(H),N,L+1]),
    case length(Rows)>L of true->{error,query_limit_exceeded};false->{ok,Rows} end
end).

runtime_binding(H,Id)->read_transaction(H,fun()->
    case loom_pg_tx:query(H,"SELECT attempt_id FROM loom.attempts WHERE instance_id=$1 AND runtime_session_id=$2",[instance(H),Id]) of
        {ok,_,[]}->none;{ok,_,[{Attempt}]}->Attempt
    end
end).
