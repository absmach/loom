%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Legacy calls use the configured backend. New instance-scoped calls use an
%% explicit store handle; opening one never changes the standalone backend.
-module(loom_store).
-include("loom_store.hrl").

-export([
    init/0,
    put/2,
    get/2,
    list/1,
    list_by/2,
    delete/2,
    append_event/1,
    list_events/1,
    next_id/1,
    next_event_id/0
]).
-export([open/1, open/2, put/3, get/3, list/2, list_by/3, delete/3,
    append_event/2, list_events/2, next_id/2, next_event_id/1]).
-export_type([handle/0]).
-export([sync/1, capabilities/1, transaction/2, read_transaction/2, commit/4, workflow_range/5, workflow_executions/3, workflow_finishes/6]).
-export([check_owner/1, authorized_transaction/4, remote_page/4, remote_held_count/1, pool_attempts/3, runtime_binding/2]).
-export([workflow_records/3, recovery_page/3, bounded_list/3]).
-export([usage_calls/2, token_charge/2, descendants/2]).

-export([budget_totals/2, held_count/1, correction_receipt_used/2, fold_costs/3]).

-export([active_run_ids/1, due_retries/3, due_runs/4, reconciliation_page/3, due_notifications/4, journal_entries/3,
    stream_page/4, stream_stats/2, memory_page/7, memory_expired/3, memory_forget/2]).

-export([workflow_attempt_timings/3]).
-export([workflow_scope_matches/3,workflow_query_range/5,workflow_query_page/5,workflow_query_finishes/6,workflow_query_executions/3]).
-export([workflow_projects/2,workflow_events/2,group_events/1,discovery_runs/3,discovery_events/2]).
-export([held_attempts/2,build_runs/6,build_children/3,existing_runs/2]).
%% Full workflow records for supplied IDs, in one read (missing IDs are left out).
%% Callers check scope and authorization; this internal storage API owns no policy.
%% Queued attempts that hold an outstanding-operation slot, for the repair at
%% instance start (loom_queued_repair). Few: PostgreSQL reads them by index.
%% Attempts of a status (queued or uncertain) recorded as holding an outstanding
%% slot. PostgreSQL returns what each row recorded when written, which a newer
%% rule can find no longer held (loom_queued_repair).
held_attempts({loom_store_pg,_}=H,Status)->loom_store_pg:held_attempts(H,Status);
held_attempts(H,Status)->[E||E=#execution{status=S}<-list(H,executions),S=:=Status,loom_store_accounting:held(E)].
%% Bad-deploy recovery (loom_bulk). build_runs: top-level runs of a scope in the
%% given statuses where a worker of `Build` claimed an attempt of the run or of a
%% run below it, as [{CreatedAt, Id}] newest first, after a `{CreatedAt, Id}`
%% (`first`: from the start). Archived runs are left out.
build_runs({loom_store_pg,_}=H,S,B,Sts,A,L)->loom_store_pg:build_runs(H,S,B,Sts,A,L);
build_runs(H,Scope,Build,Statuses,After,Limit)->
    Tops=lists:usort([top(H,Id)||Id<-touched(H,Build)]),
    Found=[{At,Id}||Id<-Tops,{ok,#project{status=S,planning_context=#{workflow:=#{created_at:=At,context:=#{scope:=In}}=W}}}<-[get(H,projects,Id)],
        In=:=Scope,lists:member(S,Statuses),not maps:is_key(archive_digest,W),After=:=first orelse {At,Id}<After],
    lists:sublist(lists:reverse(lists:sort(Found)),Limit).
%% The direct children of a run that `Build` touched, themselves or below them.
build_children({loom_store_pg,_}=H,Id,B)->loom_store_pg:build_children(H,Id,B);
build_children(H,Id,Build)->lists:usort(lists:append([below(H,Id,T)||T<-touched(H,Build)])).
%% Which of these runs are stored.
existing_runs({loom_store_pg,_}=H,Ids)->loom_store_pg:existing_runs(H,lists:usort(Ids));
existing_runs(H,Ids)->[Id||Id<-lists:usort(Ids),{ok,_}<-[get(H,projects,Id)]].
touched(H,Build)->lists:usort([E#execution.project_id||E<-list(H,executions),loom_pg_records:claimed_build(E)=:=Build]).
parent(H,Id)->case get(H,projects,Id) of
    {ok,#project{planning_context=#{workflow:=#{orchestrated_parent:=Parent}}}}->Parent;
    _->none end.
top(H,Id)->case parent(H,Id) of none->Id;Parent->top(H,Parent) end.
below(H,Run,Id)->case parent(H,Id) of none->[];Run->[Id];Parent->below(H,Run,Parent) end.
workflow_projects({loom_store_pg,_}=H,Ids)->loom_store_pg:workflow_projects(H,lists:usort(Ids));
workflow_projects(H,Ids)->[P||Id<-lists:usort(Ids),{ok,P}<-[get(H,projects,Id)]].
%% Events of supplied workflows in one read, #{Id => [Event]}, each list in
%% event order (as list_events/2). Callers bound how many IDs they pass.
workflow_events({loom_store_pg,_}=H,Ids)->loom_store_pg:workflow_events(H,lists:usort(Ids));
workflow_events(H,Ids)->
    Wanted=maps:from_keys(Ids,true),
    group_events(lists:sort(fun(A,B)->A#event.id<B#event.id end,
        [E||E<-list(H,events),maps:is_key(E#event.project_id,Wanted)])).
%% Discovery reads (loom_discovery). Callers authorize the runs they pass.
%% discovery_runs: the runs of a scope, newest first, bounded like
%% workflow_range/5: #{id, name, archived, truncated (event history floor above
%% 0), scheduled (has a retry schedule)}. Runs are never decoded on PostgreSQL.
discovery_runs({loom_store_pg,_}=H,S,L)->loom_store_pg:discovery_runs(H,S,L);
discovery_runs(H,S,L)->
    case workflow_range(H,S,0,9007199254740991,L) of
        {ok,Ps}->{ok,[begin
            W=maps:get(workflow,P#project.planning_context,#{}),
            {Floor,Archived,Scheduled}=loom_pg_records:discovery_flags(W),
            #{id=>P#project.id,name=>maps:get(name,maps:get(definition,W,#{}),<<>>),archived=>Archived,
                truncated=>Floor>0,scheduled=>Scheduled}
        end||P<-Ps]};
        Error->Error
    end.
%% discovery_events: the revision events of `runs` that match, for the event
%% feed. An event matches when its type equals `type` (<<>>: any) and its run is
%% in `matched` or its type contains `search`. Answers the matching count, a
%% digest that changes with the matching events or their runs' truncation,
%% how many of `runs` that are `truncated` have events, and one page ordered
%% newest first (at, then workflow ID, then revision descending). At most
%% `budget` events are decoded besides the page.
discovery_events({loom_store_pg,_}=H,R)->loom_store_pg:discovery_events(H,R);
discovery_events(H,#{runs:=Runs,matched:=Matched,truncated:=Truncated,type:=Type,search:=Search,offset:=Offset,limit:=Limit})->
    In=fun(L)->Set=maps:from_keys(L,true),fun(Id)->maps:is_key(Id,Set) end end,
    {IsMatched,IsTruncated}={In(Matched),In(Truncated)},
    Revisions=[E||E=#event{payload=#{workflow_revision:=_}}<-lists:append(maps:values(workflow_events(H,Runs)))],
    Matches=[E||E=#event{project_id=W,type=T}<-Revisions,
        Type=:=<<>> orelse atom_to_binary(T)=:=Type,
        IsMatched(W) orelse Search=:=<<>> orelse binary:match(string:lowercase(atom_to_binary(T)),Search)=/=nomatch],
    Digest=case Matches of
        []-> <<>>;
        _->binary:encode_hex(crypto:hash(md5,lists:join(",",[[integer_to_binary(Id),case IsTruncated(W) of true->"t";false->""end]||
            #event{id=Id,project_id=W}<-lists:keysort(#event.id,Matches)])),lowercase)
    end,
    Sorted=lists:sort(fun(A,B)->feed_key(A)=<feed_key(B) end,Matches),
    {ok,#{total=>length(Matches),digest=>Digest,
        expired=>length(lists:usort([W||#event{project_id=W}<-Revisions,IsTruncated(W)])),
        events=>lists:sublist(lists:nthtail(min(Offset,length(Sorted)),Sorted),Limit)}}.
feed_key(#event{id=Id,project_id=W,at=At,payload=#{workflow_revision:=Seq}})->{-At,W,-Seq,-Id}.
%% Group events by workflow, keeping their order.
group_events(Events)->
    lists:foldr(fun(E=#event{project_id=W},Acc)->Acc#{W=>[E|maps:get(W,Acc,[])]} end,#{},Events).
workflow_query_range({loom_store_pg,_}=H,S,F,B,L)->loom_store_pg:workflow_query_range(H,S,F,B,L);
workflow_query_range(H,S,F,B,L)->workflow_range(H,S,F,B,L).
%% Up to Limit runs of a scope created before {CreatedAt, Id}, newest first.
workflow_query_page({loom_store_pg,_}=H,S,F,B,L)->loom_store_pg:workflow_query_page(H,S,F,B,L);
workflow_query_page({Module,H},S,F,B,L)->Module:workflow_query_page({Module,H},S,F,B,L).
workflow_query_finishes({loom_store_pg,_}=H,S,St,F,B,L)->loom_store_pg:workflow_query_finishes(H,S,St,F,B,L);
workflow_query_finishes(H,S,St,F,B,L)->workflow_finishes(H,S,St,F,B,L).
%% Timing reads never hydrate operation payloads on PostgreSQL.
workflow_attempt_timings({loom_store_pg,_}=H,Ids,L)->loom_store_pg:workflow_attempt_timings(H,Ids,L);
workflow_attempt_timings(H,Ids,L)->workflow_executions(H,Ids,L).
workflow_query_executions({loom_store_pg,_}=H,Ids,L)->loom_store_pg:workflow_query_executions(H,Ids,L);
workflow_query_executions(H,Ids,L)->workflow_executions(H,Ids,L).

%% Verify a previously authorized cohort in the same snapshot as its attempts.
%% This checks current storage scope; it never replaces per-workflow host policy.
workflow_scope_matches({loom_store_pg, _} = H, Scope, Ids) ->
    loom_store_pg:workflow_scope_matches(H, Scope, Ids);
workflow_scope_matches(H, Scope, Ids) ->
    lists:all(fun(Id) ->
        case get(H, projects, Id) of
            {ok, #project{planning_context = #{workflow := #{context := #{scope := Scope}}}}} -> true;
            _ -> false
        end
    end, Ids).

%% Discovery only. Finish the read before command authorization/dispatch or
%% recovery mutations; candidates are revalidated by the normal command paths.
%% Runs due by now in due order: scheduled retries (any status but held) and,
%% with `due_runs(H, held, ...)`, delayed starts. One kind never starves the other.
due_retries({loom_store_pg, _} = H, Now, Limit) -> loom_store_pg:due_retries(H, Now, Limit);
due_retries(H, Now, Limit) -> due(H, fun(S) -> S =/= held end, Now, Limit).
due_runs({loom_store_pg, _} = H, Status, Now, Limit) -> loom_store_pg:due_runs(H, Status, Now, Limit);
due_runs(H, Status, Now, Limit) -> due(H, fun(S) -> S =:= Status end, Now, Limit).
due(H, Keep, Now, Limit) when is_integer(Now), is_integer(Limit), Limit > 0, Limit =< 1000 ->
    Ordered = lists:sort([{At, P#project.id, P} || P = #project{status = S} <- list(H, projects), Keep(S),
        At <- [loom_store_pending:retry_at(P)], is_integer(At), At =< Now]),
    [P || {_, _, P} <- lists:sublist(Ordered, Limit)].
%% A run's output stream after a sequence, and its {count, last sequence, bytes}.
stream_page({loom_store_pg, _} = H, W, After, Limit) -> loom_store_pg:stream_page(H, W, After, Limit);
stream_page(H, W, After, Limit) ->
    lists:sublist(lists:keysort(#stream_entry.id, list_by(H, stream_entries,
        fun(#stream_entry{id = {Id, N}}) -> Id =:= W andalso N > After end)), Limit).
stream_stats({loom_store_pg, _} = H, W) -> loom_store_pg:stream_stats(H, W);
stream_stats(H, W) ->
    Rows = list_by(H, stream_entries, fun(#stream_entry{id = {Id, _}}) -> Id =:= W end),
    {length(Rows), lists:max([0 | [N || #stream_entry{id = {_, N}} <- Rows]]),
        lists:sum([byte_size(term_to_binary(D)) || #stream_entry{data = D} <- Rows])}.

%% Durable memory (loom_memory): one store's keys after `After` starting with
%% `Prefix`, in key order; entries whose deadline passed; and a scope's removal.
memory_page({loom_store_pg, _} = H, Scope, Store, Prefix, After, Limit, Now) ->
    loom_store_pg:memory_page(H, Scope, Store, Prefix, After, Limit, Now);
memory_page(H, Scope, Store, Prefix, After, Limit, Now) ->
    N = byte_size(Prefix),
    lists:sublist(lists:keysort(#memory_entry.id, list_by(H, memory_entries,
        fun(#memory_entry{id = {Sc, St, K}, data = D}) ->
            X = maps:get(expires_at_unix_ms, D, null),
            (not is_integer(X) orelse X > Now) andalso Sc =:= Scope andalso St =:= Store andalso K > After
                andalso byte_size(K) >= N andalso binary:part(K, 0, N) =:= Prefix
        end)), Limit).
memory_expired({loom_store_pg, _} = H, Now, Limit) -> loom_store_pg:memory_expired(H, Now, Limit);
memory_expired(H, Now, Limit) ->
    Due = [{X, R} || R = #memory_entry{data = #{expires_at_unix_ms := X}} <- list(H, memory_entries),
        is_integer(X), X =< Now],
    [R || {_, R} <- lists:sublist(lists:sort(Due), Limit)].
memory_forget({loom_store_pg, _} = H, Scope) -> loom_store_pg:memory_forget(H, Scope);
memory_forget(H, Scope) ->
    Rows = list_by(H, memory_entries, fun(#memory_entry{id = {Sc, _, _}}) -> Sc =:= Scope end),
    [ok = delete(H, memory_entries, Id) || #memory_entry{id = Id} <- Rows],
    length(Rows).

%% One step's journal in key order, bounded to 257 rows so callers can detect
%% an overfull journal without loading an unbounded set.
journal_entries({loom_store_pg, _} = H, WorkflowId, TaskId) -> loom_store_pg:journal_entries(H, WorkflowId, TaskId);
journal_entries(H, WorkflowId, TaskId) ->
    lists:sublist(lists:keysort(#journal_entry.id, list_by(H, journal_entries,
        fun(#journal_entry{id = {W, T, _}}) -> W =:= WorkflowId andalso T =:= TaskId end)), 257).

%% IDs of the runs a process should be driving (loom_run_keeper).
active_run_ids({loom_store_pg, _} = H) -> loom_store_pg:active_run_ids(H);
active_run_ids(H) -> [P#project.id || P <- list_by(H, projects,
    fun(#project{status = S}) -> S =:= active orelse S =:= cancelling end)].

%% Undelivered notifications due at Now, the longest due first, for the instance's
%% delivery owner: Loom's own (handlers and compensations to start), or alerts.
due_notifications({loom_store_pg, _} = H, Internal, Now, Limit) ->
    loom_store_pg:due_notifications(H, Internal, Now, Limit);
due_notifications(H, Internal, Now, Limit) when is_integer(Limit), Limit > 0, Limit =< 1000 ->
    Due = [{At, N#notification.id, N} || N <- list_by(H, notifications, fun(N) ->
            N#notification.status =:= pending andalso loom_store_pending:internal(N) =:= Internal end),
        At <- [loom_store_pending:delivery_at(N)], At =< Now],
    [N || {_, _, N} <- lists:sublist(lists:sort(Due), Limit)].
reconciliation_page({loom_store_pg, _} = H, After, Limit) -> loom_store_pg:reconciliation_page(H, After, Limit);
reconciliation_page(H, After, Limit) when is_integer(Limit), Limit > 0, Limit =< 1000 ->
    Rows = lists:keysort(#execution.id, [E || E <- list(H, executions),
        loom_store_pending:reconciliation(E), (After =:= first orelse E#execution.id > After)]),
    Page = lists:sublist(Rows, Limit),
    {Page, case length(Rows) > Limit of true -> (lists:last(Page))#execution.id; false -> done end}.

budget_totals(H,Id) ->
    read_transaction(H,fun()->
        Base=budget_base(H,Id),Imported=loom_store_lifecycle:imported(H),
        Base#{global=>maps:get(global,Base)+maps:get(total,Imported),unknown=>maps:get(unknown,Base) orelse maps:get(unknown,Imported)}
    end).
budget_base({loom_store_pg, _} = H, Id) -> loom_store_pg:budget_totals(H, Id);
budget_base(H, Id) ->
    Ids = descendants(H, Id),
    lists:foldl(fun(E, A) -> case loom_store_accounting:charge(E) of
        unknown -> A#{unknown => true};
        N -> A#{global => maps:get(global, A) + N,
            workflow => maps:get(workflow, A) + case lists:member(E#execution.project_id, Ids) of true -> N; false -> 0 end}
    end end, #{unknown => false, global => 0, workflow => 0}, list(H, executions)).
held_count({loom_store_pg, _} = H) -> loom_store_pg:held_count(H);
held_count(H) -> length([E || E <- list(H, executions), loom_store_accounting:held(E)]).
correction_receipt_used({loom_store_pg, _} = H, Ref) -> loom_store_pg:correction_receipt_used(H, Ref);
correction_receipt_used(H, Ref) ->
    lists:any(fun(E) -> lists:member(Ref, loom_store_accounting:correction_refs(E)) end, list(H, executions)).
%% Database-only fold: SQL keeps all pages in one coherent snapshot. The caller
%% retains only the necessary per-workflow totals, never the entire cost ledger.
fold_costs({loom_store_pg, _} = H, F, A) -> loom_store_pg:fold_costs(H, F, A);
fold_costs(H, F, A) -> lists:foldl(F, A, list(H, cost_ledger)).

bounded_list({loom_store_pg, _} = H, Table, Limit) -> loom_store_pg:bounded_list(H, Table, Limit);
bounded_list(H, Table, Limit) when is_integer(Limit), Limit >= 0, Limit =< 100000 ->
    Rows = list(H, Table),
    case length(Rows) > Limit of true -> {error, query_limit_exceeded}; false -> {ok, Rows} end.

%% Native workflows have bounded graphs/attempts. PostgreSQL must never fall
%% back to loading an entire instance when a legacy workflow exceeds the bound.
workflow_records({loom_store_pg, _} = H, Table, Id) when Table =:= tasks; Table =:= executions ->
    case loom_store_pg:workflow_records(H, Table, Id, 10000) of
        {ok, Rows} -> Rows;
        {error, query_limit_exceeded} -> error({loom_store, query_limit_exceeded})
    end;
workflow_records(H, tasks, Id) -> list_by(H, tasks, fun(T) -> T#task.project_id =:= Id end);
workflow_records(H, executions, Id) -> list_by(H, executions, fun(E) -> E#execution.project_id =:= Id end).

%% Internal keyset cursor, never a customer authorization token. Each page is
%% read before recovery starts children, outside any retryable transaction.
recovery_page({loom_store_pg, _} = H, After, Limit) -> loom_store_pg:recovery_page(H, After, Limit);
recovery_page(H, After, Limit) when is_integer(Limit), Limit > 0, Limit =< 1000 ->
    Rows = lists:keysort(#project.id, [P || P = #project{id = Id, status = S} <- list(H, projects),
        (S =:= active orelse S =:= cancelling), (After =:= first orelse Id > After)]),
    Page = lists:sublist(Rows, Limit),
    {Page, case length(Rows) > Limit of true -> (lists:last(Page))#project.id; false -> done end}.

%% Check again after host authorization and immediately before external dispatch.
%% This cannot fence a request already sent; receiver-side fencing is host-owned.
check_owner({loom_store_pg, _} = Handle) -> loom_store_pg:sync(Handle);
check_owner(_) -> ok.

%% Transaction callbacks must contain store operations only.
%% Dispatch, authorization callbacks and messages belong after commit.
transaction(default, Fun) -> (backend()):transaction(default, Fun);
transaction({Module, _} = Handle, Fun) -> Module:transaction(Handle, Fun).

%% Internal command primitive. PostgreSQL holds writer admission across a
%% database-only snapshot, one host policy decision outside SQL, and a retryable
%% database-only commit. Policy must be prompt and non-reentrant. The temporary
%% legacy backends retain their existing lock-and-authorize transaction behavior.
authorized_transaction({loom_store_pg, _} = H, Read, Authorize, Write) ->
    loom_pg_tx:authorized(H, Read, Authorize, Write);
authorized_transaction(H, Read, Authorize, Write) ->
    transaction(H, fun() ->
        Snapshot = Read(),
        case Authorize(Snapshot) of ok -> Write(Snapshot); Error -> Error end
    end).

%% Coherent query snapshots may share locks with other readers. Callbacks must
%% contain reads only. Nested snapshots preserve their enclosing write context.
read_transaction(default, Fun) -> (backend()):read_transaction(default, Fun);
read_transaction({Module, _} = Handle, Fun) -> Module:read_transaction(Handle, Fun).

capabilities(default) -> (backend()):capabilities();
capabilities({Module, _}) -> Module:capabilities().

%% Conditions compare the entire prior value (or require absence). State,
%% command receipts and intents are ordinary records in the same commit.
%% Allocate event IDs under the transaction lock, never before it.
commit(Handle, Conditions, Writes, Events) ->
    transaction(Handle, fun() ->
        case lists:all(fun({Table, Key, Expected}) -> get(Handle, Table, Key) =:= Expected end, Conditions) of
            false -> {error, conflict};
            true ->
                lists:foreach(fun({Table, Record}) -> put(Handle, Table, Record) end, Writes),
                lists:foreach(fun(Event) -> append_event(Handle,
                    setelement(2, Event, next_event_id(Handle))) end, Events),
                ok
        end
    end).

%% A write-ahead barrier before dispatching external effects and acknowledging
%% commands. ETS is explicitly ephemeral; PostgreSQL owns durable commits.
sync({loom_store_pg, _} = H) -> loom_store_pg:sync(H);
sync({loom_store_ets, _}) -> ok;
sync(default) -> ok.

-opaque handle() :: {loom_store_ets, map()} | {loom_store_pg, map()} | {loom_store_snapshot, map()} | default.

-spec open(binary()) -> {ok, handle()} | {error, term()}.
open(_) -> {error, explicit_storage_required}.
open(InstanceId, {postgres, #{name := Name, config := Config} = Pool})
        when is_atom(Name), is_map(Config) -> loom_store_pg:open(InstanceId, Pool);
open(InstanceId, ets) when is_binary(InstanceId), byte_size(InstanceId) > 0, byte_size(InstanceId) =< 256 ->
    case unicode:characters_to_binary(InstanceId, utf8, utf8) =:= InstanceId of
        true -> loom_store_ets:open();
        false -> {error, invalid_instance_id}
    end;
open(_, ets) -> {error, invalid_instance_id};
open(_, _) -> {error, invalid_storage_mode}.

put(default, Table, Record) -> ?MODULE:put(Table, Record);
put({Module, _} = Handle, Table, Record) when Module =:= loom_store_ets; Module =:= loom_store_pg -> Module:put(Handle, Table, Record).
get(default, Table, Key) -> get(Table, Key);
get({Module, _} = Handle, Table, Key) when Module =:= loom_store_ets; Module =:= loom_store_pg; Module =:= loom_store_snapshot -> Module:get(Handle, Table, Key).
list(default, Table) -> list(Table);
list({Module, _} = Handle, Table) when Module =:= loom_store_ets; Module =:= loom_store_pg; Module =:= loom_store_snapshot -> Module:list(Handle, Table).
%% Read at most Limit workflow records plus one index-key lookahead. An
%% oversized creation cohort fails explicitly; totals are never truncated.
workflow_range({Module, _} = Handle, Scope, From, Before, Limit) ->
    Module:workflow_range(Handle, Scope, From, Before, Limit).
%% Bounded attempt records for supplied workflow IDs, across the whole set.
%% Callers authorize the workflows; this internal storage API owns no policy.
workflow_executions({Module, _} = Handle, Ids, Limit) ->
    Module:workflow_executions(Handle, lists:usort(Ids), Limit).
workflow_finishes({Module, _} = Handle, Scope, Statuses, From, Before, Limit) ->
    Module:workflow_finishes(Handle, Scope, lists:usort(Statuses), From, Before, Limit).
list_by(Handle, Table, FilterFun) -> lists:filter(FilterFun, list(Handle, Table)).
delete(default, Table, Key) -> delete(Table, Key);
delete({Module, _} = Handle, Table, Key) when Module =:= loom_store_ets; Module =:= loom_store_pg -> Module:delete(Handle, Table, Key).
append_event(default, Event) -> append_event(Event);
append_event({Module, _} = Handle, Event) when Module =:= loom_store_ets; Module =:= loom_store_pg -> Module:append_event(Handle, Event).
list_events(default, ProjectId) -> list_events(ProjectId);
list_events({Module, _} = Handle, ProjectId) when Module =:= loom_store_ets; Module =:= loom_store_pg; Module =:= loom_store_snapshot -> Module:list_events(Handle, ProjectId).
next_id(default, Prefix) -> next_id(Prefix);
next_id({Module, _} = Handle, Prefix) when Module =:= loom_store_ets; Module =:= loom_store_pg -> Module:next_id(Handle, Prefix).
next_event_id(default) -> next_event_id();
next_event_id({Module, _} = Handle) when Module =:= loom_store_ets; Module =:= loom_store_pg -> Module:next_event_id(Handle).

-spec backend() -> module().
backend() ->
    case application:get_env(loom_store, backend, loom_store_ets) of
        loom_store_ets -> loom_store_ets;
        _ -> error(invalid_storage_mode)
    end.

init() -> (backend()):init().

put(Table, Record) -> (backend()):put(Table, Record).

get(Table, Key) -> (backend()):get(Table, Key).

list(Table) -> (backend()):list(Table).

-spec list_by(atom(), fun((tuple()) -> boolean())) -> [tuple()].
list_by(Table, FilterFun) ->
    lists:filter(FilterFun, list(Table)).

delete(Table, Key) -> (backend()):delete(Table, Key).

append_event(Event) -> (backend()):append_event(Event).

list_events(ProjectId) -> (backend()):list_events(ProjectId).

next_id(Prefix) -> (backend()):next_id(Prefix).

next_event_id() -> (backend()):next_event_id().

remote_held_count({loom_store_pg,_}=H)->loom_store_pg:remote_held_count(H);
remote_held_count(H)->length([E || E <- list(H,executions), maps:is_key(remote_worker,E#execution.result), loom_store_accounting:held(E)]).
remote_page({loom_store_pg,_}=H,Scope,After,Limit)->loom_store_pg:remote_page(H,Scope,After,Limit);
remote_page(H,Scope,After,Limit) when is_integer(Limit),Limit>0,Limit=<64 ->
    lists:sublist(lists:keysort(#execution.id,[E || E=#execution{status=running} <- list(H,executions),
        E#execution.id>After, maps:is_key(remote_worker,E#execution.result),
        {ok,#project{status=active,planning_context=#{workflow:=#{context:=#{scope:=S}}}}} <- [get(H,projects,E#execution.project_id)], S=:=Scope]),Limit).

usage_calls({loom_store_pg, _} = H, Id) -> loom_store_pg:usage_calls(H, Id);
usage_calls(H, Id) -> lists:sublist([R || R = #usage_call{data = #{attempt_id := Attempt}} <-
    list(H, usage_calls), Attempt =:= Id], 129).
token_charge({loom_store_pg, _} = H, Id) -> loom_store_pg:token_charge(H, Id);
token_charge(H, Id) ->
    Ids = descendants(H, Id),
    lists:sum([maps:get(tokens, maps:get(settlement, D, #{}), maps:get(max_tokens, D)) ||
        #usage_call{data = D} <- list(H, usage_calls), lists:member(maps:get(workflow_id, D), Ids)]).
descendants(H, Id) -> descendants(H, [Id], [Id], 0).
descendants(_, _, Found, 8) -> Found;
descendants(H, Parents, Found, Depth) ->
    Next = [P#project.id || P <- list(H, projects),
        lists:member(maps:get(orchestrated_parent, maps:get(workflow, P#project.planning_context, #{}), none), Parents),
        not lists:member(P#project.id, Found)],
    case Next of [] -> Found; _ -> descendants(H, Next, Found ++ Next, Depth + 1) end.

pool_attempts({loom_store_pg,_}=H,N,L)->loom_store_pg:pool_attempts(H,N,L);
pool_attempts(H,N,L)->
    Rows=[E || E<-list(H,executions),loom_store_accounting:pool_name(E)=:=N,
        loom_store_accounting:pool_pending(E) orelse loom_store_accounting:pool_held(E)],
    case length(Rows)>L of true->{error,query_limit_exceeded};false->{ok,Rows} end.

runtime_binding({loom_store_pg,_}=H,Id)->loom_store_pg:runtime_binding(H,Id);
runtime_binding(H,Id)->
    case [E#execution.id || E=#execution{result=#{remote_worker:=#{runtime_session:=#{session_id:=SessionId}}}} <- list(H,executions),SessionId=:=Id] of
        []->none;[Attempt|_]->Attempt
    end.
