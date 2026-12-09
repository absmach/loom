%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Offline native projection; never open an instance, allocate IDs or activate.
-module(loom_pg_project).
-export([install/1,chunk/5,status/2,phases/0]).
%% SELECT-only replay helpers shared with the offline verifier.
-export([check/1,progress/2,project/5,counters/3]).

phases()->[projects,tasks,executions,events,notifications,cost_ledger,activity,
    bulk_commands,capacity_controls,workflow_schedules,schedule_commands,schedule_occurrences,counters].

install(C)->loom_pg_stage:protect(fun()->
    {ok,#{schema_version:=9}}=loom_pg_migrations:check(C),
    loom_pg_stage:tx(C,write,fun(P)->
        q(P,"SELECT pg_advisory_xact_lock(74219931005)",[]),
        loom_pg_stage:check(P),
        case q(P,"SELECT to_regclass('loom_stage.projection_version')::text",[]) of
            {ok,_,[{null}]}->
                Results=epgsql:squery(P,sql()),
                need(is_list(Results) andalso lists:all(fun({ok,_,_})->true;(_)->false end,Results),install_failed),
                {ok,1}=q(P,"INSERT INTO loom_stage.projection_version VALUES (1,$1)",[loom_pg_stage:hash(sql())]),
                {ok,1}=q(P,"UPDATE loom_stage.version SET catalog_checksum=$1",[loom_pg_stage:catalog(P)]);
            _->ok
        end,
        check(P),#{projection_version=>1,activation_ready=>false}
    end)
end).

chunk(C,Id,Hash,Phase,Number)->loom_pg_stage:protect(fun()->
    need(lists:member(Phase,phases()),invalid_projection_phase),
    {ok,#{schema_version:=9}}=loom_pg_migrations:check(C),
    loom_pg_archive:load_atoms(),
    loom_pg_stage:tx(C,write,fun(P)->
        check(P),M=loom_pg_stage:locked(P,Id),loom_pg_stage:guard(P,Id,M),trusted(P,Hash),
        Chunks=maps:get(<<"chunks">>,M),Total=length(Chunks),
        need(is_integer(Number) andalso Number>=0 andalso Number<Total,invalid_chunk),
        #{staged_chunks:=StagedChunks,staged_rows:=Staged}=loom_pg_stage:progress(P,M),
        need(StagedChunks=:=Total andalso Staged=:=maps:get(<<"row_count">>,M),incomplete_staging),
        %% Dependency phases finish before any child rows are inserted. Source
        %% chunks may have arbitrary order; every pass remains <=128 archive rows.
        Earlier=lists:takewhile(fun(T)->T=/=Phase end,phases()),
        lists:foreach(fun(T)->
            {ok,_,[{N}]}=q(P,"SELECT count(*) FROM loom_stage.projection_chunks WHERE phase=$1",[atom_to_binary(T)]),
            need(N=:=Total,incomplete_projection)
        end,Earlier),
        Desc=lists:nth(Number+1,Chunks),D=maps:get(<<"sha256">>,Desc),
        loom_pg_stage:verify_chunk(P,Number,D,maps:get(<<"rows">>,Desc),maps:get(<<"bytes">>,Desc)),
        {ok,_,Rs}=q(P,"SELECT payload FROM loom_stage.rows WHERE chunk_number=$1 ORDER BY row_number",[Number]),
        {ok,_,Receipts}=q(P,"SELECT digest,row_count FROM loom_stage.projection_chunks WHERE phase=$1 AND chunk_number=$2",
            [atom_to_binary(Phase),Number]),
        Replay=case Receipts of []->false;[{D,_}]->true;_->throw({stage,projection_conflict}) end,
        Count=case Phase of
            counters when Number=:=0->counters(P,M,Replay);
            counters->0;
            _->lists:sum([project(P,M,Phase,B,Replay)||{B}<-Rs])
        end,
        case Replay of
            true->need(Receipts=:=[{D,Count}],corrupt_projection);
            false->{ok,1}=q(P,"INSERT INTO loom_stage.projection_chunks(phase,chunk_number,digest,row_count) VALUES ($1,$2,$3,$4)",
                [atom_to_binary(Phase),Number,D,Count])
        end,
        progress(P,M)
    end)
end).
status(C,Id)->loom_pg_stage:protect(fun()->
    loom_pg_stage:tx(C,read,fun(P)->
        check(P),
        {ok,_,[{Id,B,H}]}=q(P,"SELECT migration_id,manifest,manifest_sha256 FROM loom_stage.bundle",[]),
        need(loom_pg_stage:hash(B)=:=H,manifest_mismatch),M=json:decode(B),
        loom_pg_stage:guard(P,Id,M),progress(P,M)
    end)
end).

project(P,M,Phase,B,Replay)->
    case loom_pg_archive:envelope(B) of
        {<<"loom_scoped_records">>,[Key,NS,[<<"t">>,Fields]=Value]}->
            [<<"t">>,[Instance,[<<"a">>,Logical],K]]=Key,
            need(NS=:=[<<"t">>,[Instance,[<<"a">>,Logical]]],invalid_source_record),
            case Logical=:=atom_to_binary(Phase) of
                false->0;
                true->
                    I=loom_pg_archive:decode(Instance),
                    need(lists:member(I,instances(M)),invalid_reference),
                    [_,K|_]=Fields,
                    R=loom_pg_archive:decode(Value),
                    need(valid_record(Phase,R),invalid_source_record),
                    references(P,I,Phase,R),
                    {Table,Keys}=loom_pg_records:table(Phase),
                    {Cols,Vs}=projection(P,I,Phase,R),
                    {Parent,Collection}=loom_pg_collections:split(R),
                    put(P,Replay,Table,["instance_id"|Keys],["instance_id"|Cols]++["payload"],
                        [I|Vs]++[encode(Parent)]),
                    collection(P,I,Collection,Replay),
                    corrections(P,I,Phase,R,Replay),1
            end;
        _->0
    end.
valid_record(T,R)->
    {Tag,Size}=case T of projects->{project,6};tasks->{task,11};executions->{execution,13};
        events->{event,7};notifications->{notification,10};cost_ledger->{cost_ledger_entry,3};
        activity->{activity,3};bulk_commands->{bulk_command,3};capacity_controls->{capacity_control,3};
        workflow_schedules->{workflow_schedule,3};schedule_commands->{schedule_command,3};
        schedule_occurrences->{schedule_occurrence,3} end,
    is_tuple(R) andalso tuple_size(R)=:=Size andalso element(1,R)=:=Tag.

projection(P,I,activity,{activity,Id,D})->
    {ok,_,[{W}]}=q(P,"SELECT workflow_id FROM loom.attempts WHERE instance_id=$1 AND attempt_id=$2",[I,Id]),
    {["attempt_id","workflow_id","next_sequence","report_revision"],
        [Id,W,maps:get(next_sequence,D,1),maps:get(revision,maps:get(attempt_report,D,#{}),0)]};
projection(_,_,T,R)->loom_pg_records:row(undefined,T,R).

%% SQL also enforces composite task/workflow and schedule/scope relationships.
%% Check optional references which native SQL intentionally permits to be NULL.
references(P,I,T,R) when T=:=executions;T=:=events;T=:=notifications->
    W=element(3,R),exists(P,"workflows","workflow_id",I,W),
    case element(4,R) of
        undefined->ok;
        Task->{ok,_,Rows}=q(P,"SELECT workflow_id FROM loom.tasks WHERE instance_id=$1 AND task_id=$2",[I,Task]),
              need(Rows=:=[{W}],invalid_reference)
    end;
references(P,I,tasks,R)->exists(P,"workflows","workflow_id",I,element(3,R));
references(P,I,cost_ledger,{cost_ledger_entry,_,D})->exists(P,"workflows","workflow_id",I,maps:get(project_id,D));
references(P,I,activity,{activity,Id,_})->exists(P,"attempts","attempt_id",I,Id);
references(_,_,_,_)->ok.
exists(P,Table,K,I,V)->
    {ok,_,[{Found}]}=q(P,["SELECT EXISTS(SELECT 1 FROM loom.",Table," WHERE instance_id=$1 AND ",K,"=$2)"],[I,V]),
    need(Found,invalid_reference).

collection(_,_,none,_)->ok;
collection(P,I,{Kind,Id,Entries},Replay)->
    {Table,Parent,Key}=case Kind of history->{"task_history","task_id","ordinal"};
        commands->{"workflow_commands","workflow_id","command_id"};
        attempt->{"attempt_fields","attempt_id","field_key"} end,
    lists:foreach(fun({K,V})->put(P,Replay,Table,["instance_id",Parent,Key],
        ["instance_id",Parent,Key,"payload"],[I,Id,K,encode(V)]) end,Entries),
    {ok,_,[{N}]}=q(P,["SELECT count(*) FROM loom.",Table," WHERE instance_id=$1 AND ",Parent,"=$2"],[I,Id]),
    need(N=:=length(Entries),corrupt_projection).
corrections(P,I,executions,R,Replay)->
    Id=element(2,R),Refs=loom_store_accounting:correction_refs(R),
    lists:foreach(fun(Ref)->put(P,Replay,"usage_correction_refs",["instance_id","receipt_ref","attempt_id"],
        ["instance_id","receipt_ref","attempt_id"],[I,Ref,Id]) end,Refs),
    {ok,_,[{N}]}=q(P,"SELECT count(*) FROM loom.usage_correction_refs WHERE instance_id=$1 AND attempt_id=$2",[I,Id]),
    need(N=:=length(Refs),corrupt_projection);
corrections(_,_,_,_,_)->ok.
counters(P,M,Replay)->
    Is=maps:get(<<"instances">>,M),
    lists:foreach(fun(V)->
        I=base64:decode(maps:get(<<"id">>,V)),N=maps:get(<<"counter">>,V),
        need(is_integer(N) andalso N>=maps:get(<<"allocated_floor">>,V) andalso N=<9007199254740991,invalid_counter),
        put(P,Replay,"counters",["instance_id","counter_key"],["instance_id","counter_key","value"],[I,<<"sequence">>,N])
    end,Is),length(Is).

put(P,false,Table,_Keys,Cols,Vs)->
    %% No upsert: unrelated rows or duplicate source identities cannot overwrite.
    {ok,1}=q(P,["INSERT INTO loom.",Table," (",join(Cols),") VALUES (",slots(length(Vs)),")"],Vs);
put(P,true,Table,Keys,Cols,Vs)->
    Map=maps:from_list(lists:zip(Cols,Vs)),
    Where=join_where(Keys),
    {ok,_,Rows}=q(P,["SELECT ",join(Cols)," FROM loom.",Table," WHERE ",Where],[maps:get(K,Map)||K<-Keys]),
    need(Rows=:=[list_to_tuple(Vs)],corrupt_projection).

progress(P,M)->
    {ok,_,Rows}=q(P,"SELECT phase,count(*),sum(row_count)::bigint FROM loom_stage.projection_chunks GROUP BY phase ORDER BY phase",[]),
    Total=length(maps:get(<<"chunks">>,M)),
    Complete=length(Rows)=:=length(phases()) andalso lists:all(fun({_,N,_})->N=:=Total end,Rows),
    %% Counts detect unrelated/extra parents. Every receipt replay separately
    %% compares native payload, indexed fields and all collection children.
    case Complete of true->lists:foreach(fun(T)->
        Name=case T of counters->"counters";_->{V,_}=loom_pg_records:table(T),V end,
        [{_,_,Expected}]=[R||R={Phase,_,_}<-Rows,Phase=:=atom_to_binary(T)],
        {ok,_,[{Actual}]}=q(P,["SELECT count(*) FROM loom.",Name],[]),need(Actual=:=Expected,corrupt_projection),
        Wanted=case T of
            counters->lists:sort([{I,1}||I<-instances(M)]);
            _->lists:sort([{base64:decode(maps:get(<<"instance">>,V)),maps:get(<<"rows">>,V)}
                ||V<-maps:get(<<"logical_counts">>,M),maps:get(<<"table">>,V)=:=atom_to_binary(T)])
        end,
        {ok,_,Counts}=q(P,["SELECT instance_id,count(*) FROM loom.",Name," GROUP BY instance_id ORDER BY instance_id"],[]),
        need(Counts=:=Wanted,corrupt_projection)
    end,phases());false->ok end,
    #{state=><<"importing">>,projection_complete=>Complete,activation_ready=>false,
      phases=>[#{phase=>T,chunks=>N,rows=>R}||{T,N,R}<-Rows],
      host_migrations_required=>map_size(maps:get(<<"host_migrations">>,M)),
      semantic_validation=><<"pending">>}.
trusted(P,H)->{ok,_,[{Stored}]}=q(P,"SELECT manifest_sha256 FROM loom_stage.bundle",[]),need(H=:=Stored,manifest_mismatch).
instances(M)->[base64:decode(maps:get(<<"id">>,I))||I<-maps:get(<<"instances">>,M)].
check(P)->loom_pg_stage:check(P),
    {ok,_,[{1,H}]}=q(P,"SELECT version,checksum FROM loom_stage.projection_version",[]),
    need(H=:=loom_pg_stage:hash(sql()),incompatible_projection_schema).
sql()->{ok,B}=file:read_file(filename:join(filename:dirname(code:which(?MODULE)),"0002_projection.sql")),B.
encode(V)->case loom_pg_codec:encode(V) of {ok,B}->B;_->throw({stage,unsupported_native_value}) end.
q(P,S,A)->loom_pg_stage:q(P,S,A).
need(B,R)->loom_pg_stage:need(B,R).
join(L)->lists:join(",",L).
slots(N)->join([["$",integer_to_list(I)]||I<-lists:seq(1,N)]).
join_where(Keys)->lists:join(" AND ",[[K,"=$",integer_to_list(N)]||{K,N}<-lists:zip(Keys,lists:seq(1,length(Keys)))]).
