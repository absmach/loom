%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% GC shares archive publication's single-owner mutex and requires exclusive storage.
-module(loom_archive_gc).
-include_lib("loom_store/include/loom_store.hrl").
-export([run/4]).
run(A,#{archive:=#{module:=loom_archive_files,options:=Opts}}=O,C,Cmd)->
    try
        S=loom_services:store(O),Live=live(S,O),Config=Opts#{instance_id=>maps:get(instance_id,O)},
        case A of
            archive_gc_preview->loom_archive_files:gc_preview(Config,Live,maps:with([after_id,limit,min_age_ms],Cmd));
            archive_gc_prune->prune(S,O,C,Cmd,Config,Live)
        end
    catch error:{loom_lifecycle,Reason}->loom_workflow:error_result(Reason);
          error:_ ->loom_workflow:error_result(archive_gc_unavailable)
    end;
run(_,_,_,_)->loom_workflow:error_result(archive_gc_unavailable).
prune(S,O,#{scope:=Sc}=C,Cmd,Config,Live)->
    Id=maps:get(command_id,Cmd),
    Plan=case loom_store_lifecycle:get(S,Sc,gc_intent,Id) of
        none->
            {ok,Page}=loom_archive_files:gc_preview(Config,Live,maps:with([after_id,limit,min_age_ms],Cmd)),
            case maps:get(digest,Cmd)=:=maps:get(digest,Page) of
                true->loom_store_lifecycle:put(S,Sc,gc_intent,Id,Page),Page;
                false->error({loom_lifecycle,stale_revision}) end;
        Saved->Saved
    end,
    %% Re-read references on every retry. A publication since the interrupted
    %% deletion protects its objects even when they belonged to the old plan.
    Candidates=[R||#{object:=N}=R<-maps:get(candidates,Plan),not lists:member(N,Live)],
    case loom_authorization:check(O,lifecycle_archive,C,#{command=>Cmd,evidence=>Plan}) of
        ok->ok=loom_archive_files:gc_delete(Config,Candidates),
            {ok,#{schema_version=>1,deleted=>length(Candidates),next_after=>maps:get(next_after,Plan)}};
        Error->Error
    end.
live({loom_store_pg,#{instance:=I}}=S,O)->
    Rows=loom_store:read_transaction(S,fun()->
        {ok,_,Rs}=loom_pg_tx:query(S,"SELECT payload FROM loom.lifecycle WHERE instance_id=$1 AND kind='archive' ORDER BY scope,entry_id LIMIT 1001",[I]),Rs end),
    live_records([loom_pg_records:decode(B)||{B}<-Rows],O);
live(S,O)->live_records([R||R=#lifecycle{id={_,archive,_}}<-loom_store:list(S,lifecycle)],O).
live_records(Rows,#{archive:=#{options:=Opts},instance_id:=I})->
    case length(Rows)=<1000 of true->ok;false->error({loom_store,query_limit_exceeded}) end,
    lists:usort(lists:append([begin
        #{manifest_digest:=H}=D,
        {ok,B}=loom_archive_files:get(H,Opts),
        #{instance_id:=I,scope:=Sc,workflow_id:=W,parts:=Parts}=loom_pg_records:decode(B),
        [H|[maps:get(hash,P)||P<-Parts]]
    end || #lifecycle{id={Sc,archive,W},data=D}<-Rows])).
