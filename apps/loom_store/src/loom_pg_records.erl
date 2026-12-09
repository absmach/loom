%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Private record projections. SQL identifiers come only from this fixed catalogue.
-module(loom_pg_records).
-include("loom_store.hrl").
-export([table/1, key/2, row/3, encode/1, decode/1, floor/2, discovery_flags/1, claimed_build/1]).

table(lifecycle)->{"lifecycle",["scope","kind","entry_id"]};
table(projects)->{"workflows",["workflow_id"]};
table(usage_calls)->{"usage_calls",["scope","call_id"]};
table(journal_entries)->{"journal_entries",["workflow_id","task_id","entry_key"]};
table(stream_entries)->{"stream_entries",["workflow_id","sequence"]};
table(memory_entries)->{"memory_entries",["scope","store","memory_key"]};
table(resource_leases)->{"resource_leases",["scope","resource_id"]};
table(lease_commands)->{"lease_commands",["scope","command_id"]};
table(tasks)->{"tasks",["task_id"]};
table(executions)->{"attempts",["attempt_id"]};
table(events)->{"events",["event_id"]};
table(notifications)->{"notifications",["notification_id"]};
table(cost_ledger)->{"cost_ledger",["entry_id"]};
table(activity)->{"activity",["attempt_id"]};
table(bulk_commands)->{"bulk_commands",["command_id"]};
table(capacity_controls)->{"capacity_controls",["control_key"]};
table(workflow_schedules)->{"workflow_schedules",["scope","schedule_id"]};
table(schedule_commands)->{"schedule_commands",["scope","command_id"]};
table(schedule_occurrences)->{"schedule_occurrences",["scope","schedule_id","occurrence_id"]};
table(_)->error({postgres,invalid_table}).

key(lifecycle,{Scope,Kind,Id})->[encode(Scope),atom_to_binary(Kind),Id];
key(capacity_controls,K)->[encode(K)];
key(usage_calls,{Scope,Id})->[encode(Scope),Id];
key(journal_entries,{W,T,K})->[W,T,K];
key(stream_entries,{W,N})->[W,N];
key(memory_entries,{Scope,S,K})->[encode(Scope),S,K];
key(resource_leases,{Scope,Id})->[encode(Scope),Id];
key(lease_commands,{Scope,Id})->[encode(Scope),Id];
key(workflow_schedules,{Scope,Id})->[encode(Scope),Id];
key(schedule_commands,{Scope,Id})->[encode(Scope),Id];
key(schedule_occurrences,{{Scope,Id},N})->[encode(Scope),Id,N];
key(_,Id)->[Id].

row(_,lifecycle,#lifecycle{id={Scope,Kind,Id},data=D}) ->
    {["scope","account_scope","kind","entry_id","active","charge"],[encode(Scope),account(Scope),atom_to_binary(Kind),Id,maps:get(activated,D,false),case maps:get(accounting_included,D,true) of true->maps:get(microunits,D,null);false->0 end]};
row(_,projects,P = #project{id=Id,status=S,planning_context=C}) ->
    W=maps:get(workflow,C,#{}), Context=maps:get(context,W,#{}),
    Scope=case maps:find(scope,Context) of {ok,V}->encode(V);error->null end,
    Name=maps:get(name,maps:get(definition,W,#{}),null),
    {["workflow_id","scope","status","revision","created_at_ms","finished_at_ms","name","next_due_at_ms","parent_workflow_id","account_scope",
        "history_floor","archived","retry_scheduled"],
        [Id,Scope,status(S),maps:get(revision,W,0),time(maps:get(created_at,W,null)),
            time(maps:get(finished_at,W,null)),nullable(Name),loom_store_pending:retry_at(P),maps:get(orchestrated_parent,W,null),account(maps:get(scope,Context,#{})),
            history_floor(W),maps:is_key(archive_digest,W),retry_scheduled(W)]};
row(_,usage_calls,#usage_call{id={Scope,Id},data=D}) ->
    {["scope","call_id","workflow_id","attempt_id","token_charge"],
        [encode(Scope),Id,maps:get(workflow_id,D),maps:get(attempt_id,D),
            maps:get(tokens,maps:get(settlement,D,#{}),maps:get(max_tokens,D))]};
row(_,memory_entries,#memory_entry{id={Scope,S,K},data=D}) ->
    {["scope","store","memory_key","expires_at_ms"],[encode(Scope),S,K,time(maps:get(expires_at_unix_ms,D,null))]};
row(_,stream_entries,#stream_entry{id={W,N}}) ->
    {["workflow_id","sequence"],[W,N]};
row(_,journal_entries,#journal_entry{id={W,T,K},data=D}) ->
    {["workflow_id","task_id","entry_key","status"],[W,T,K,status(maps:get(status,D))]};
row(_,resource_leases,#resource_lease{id={Scope,Id},data=D}) ->
    {["scope","resource_id","fence"],[encode(Scope),Id,maps:get(fence,D)]};
row(_,lease_commands,#lease_command{id={Scope,Id}}) ->
    {["scope","command_id"],[encode(Scope),Id]};
row(_,tasks,#task{id=Id,project_id=W,status=S}) ->
    {["task_id","workflow_id","status"],[Id,W,status(S)]};
row(_,executions,E = #execution{id=Id,project_id=W,task_id=T,attempt=N,status=S,queued_at=Q,started_at=B,finished_at=F}) ->
    {["attempt_id","workflow_id","task_id","attempt_number","status","queued_at_ms","started_at_ms","finished_at_ms","charge_microunits","capacity_held","reconciliation_pending","remote_worker","pool_name","pool_pending","pool_held","runtime_session_id","worker_build"],
        [Id,W,nullable(T),N,status(S),time(Q),time(B),time(F),
            case loom_store_accounting:charge(E) of unknown -> null; Charge -> Charge end, loom_store_accounting:held(E),loom_store_pending:reconciliation(E),maps:is_key(remote_worker,E#execution.result),loom_store_accounting:pool_name(E),loom_store_accounting:pool_pending(E),loom_store_accounting:pool_held(E),maps:get(session_id,maps:get(runtime_session,maps:get(remote_worker,E#execution.result,#{}),#{}),null),claimed_build(E)]};
row(_,events,#event{id=Id,project_id=W,type=T,payload=D,at=At}) ->
    {["event_id","workflow_id","sequence","event_type","at_ms"],
        [Id,W,maps:get(workflow_revision,D,Id),status(T),time(At)]};
row(_,notifications,N=#notification{id=Id,project_id=W,status=S}) ->
    {["notification_id","workflow_id","status","due_at_ms","internal"],
        [Id,W,status(S),loom_store_pending:delivery_at(N),loom_store_pending:internal(N)]};
row(_,cost_ledger,#cost_ledger_entry{id=Id,data=D}) ->
    {["entry_id","workflow_id"],[Id,maps:get(project_id,D)]};
row(H,activity,#activity{id=Id,data=D}) ->
    {loom_store_pg,#{instance:=I}}=H,
    case loom_pg_tx:query(H,"SELECT workflow_id FROM loom.attempts WHERE instance_id=$1 AND attempt_id=$2",[I,Id]) of
        {ok,_,[{W}]} ->
            {["attempt_id","workflow_id","next_sequence","report_revision"],
                [Id,W,maps:get(next_sequence,D,1),maps:get(revision,maps:get(attempt_report,D,#{}),0)]};
        _ -> error({postgres,invalid_reference})
    end;
row(_,bulk_commands,#bulk_command{id=Id,data=D}) ->
    {["command_id","scope","actor_id","digest"],
        [Id,encode(maps:get(scope,D,#{})),maps:get(actor_id,D,null),maps:get(digest,D,null)]};
row(_,capacity_controls,#capacity_control{id=Id}) -> {["control_key"],[encode(Id)]};
row(_,workflow_schedules,#workflow_schedule{id={Scope,Id},data=D}) ->
    {["scope","schedule_id","revision","enabled","next_due_at_ms"],
        [encode(Scope),Id,maps:get(revision,D,0),maps:get(enabled,D,false),time(maps:get(next_due,D,null))]};
row(_,schedule_commands,#schedule_command{id={Scope,Id}}) ->
    {["scope","command_id"],[encode(Scope),Id]};
row(_,schedule_occurrences,#schedule_occurrence{id={{Scope,Id},N},data=D}) ->
    {["scope","schedule_id","occurrence_id","workflow_id"],
        [encode(Scope),Id,N,maps:get(workflow_id,D,null)]};
row(_,_,_) -> error({postgres,invalid_record}).

encode(V) -> case loom_pg_codec:encode(V) of {ok,B}->B; _->error({postgres,invalid_store_value}) end.
decode(B) -> case loom_pg_codec:decode(B) of {ok,V}->V; _->error({postgres,invalid_store_encoding}) end.
status(A) when is_atom(A)->atom_to_binary(A,utf8).
%% The build of the worker that claimed a remote attempt, or null. A column since
%% schema 20 (loom_pg_builds_v20 backfills older attempts).
claimed_build(#execution{result=#{remote_worker:=#{worker_build:=B}}}) when is_binary(B)->B;
claimed_build(_)->null.
%% Discovery flags of a run's metadata: {HistoryFloor, Archived, RetryScheduled}.
%% Columns since schema 19 (loom_pg_discovery_v19 backfills older runs).
discovery_flags(W)->{history_floor(W),maps:is_key(archive_digest,W),retry_scheduled(W)}.
history_floor(W)->case maps:get(event_history_floor,W,0) of N when is_integer(N),N>=0->N;_->0 end.
retry_scheduled(W)->case maps:get(retry_schedule,W,#{}) of #{command:=_}->true;_->false end.
nullable(undefined)->null;
nullable(V)->V.
time(N) when is_integer(N),N>=0,N=<9007199254740991->N;
time(_)->null.
floor(events,#event{id=N}) when is_integer(N),N>0->N;
floor(executions,#execution{id= <<"execution-",N/binary>>})->
    try max(0,binary_to_integer(N)) catch _:_ ->0 end;
floor(_,_)->0.

account(#{application:=A,tenant:=T})->encode(#{application=>A,tenant=>T});
account(_)->null.
