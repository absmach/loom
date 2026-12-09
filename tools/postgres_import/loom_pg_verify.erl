%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Read-only, bounded engine preflight. Never grants host authority or activation.
-module(loom_pg_verify).
-export([chunk/4,within/5]).
chunk(C,Id,Hash,N)->loom_pg_stage:protect(fun()->
    {ok,#{schema_version:=9}}=loom_pg_migrations:check(C),
    loom_pg_archive:load_atoms(),
    loom_pg_stage:tx(C,read,fun(P)->
        within(P,Id,Hash,N,true)
    end)
end).
within(P,Id,Hash,N,Guard)->
        loom_pg_project:check(P),
        {ok,_,[{Id,B,H}]}=loom_pg_stage:q(P,"SELECT migration_id,manifest,manifest_sha256 FROM loom_stage.bundle",[]),
        loom_pg_stage:need(H=:=Hash andalso loom_pg_stage:hash(B)=:=Hash,manifest_mismatch),
        M=json:decode(B),case Guard of true->loom_pg_stage:guard(P,Id,M);false->ok end,
        #{projection_complete:=Complete}=loom_pg_project:progress(P,M),
        loom_pg_stage:need(Complete,incomplete_projection),
        Chunks=maps:get(<<"chunks">>,M),
        loom_pg_stage:need(is_integer(N) andalso N>=0 andalso N<length(Chunks),invalid_chunk),
        Desc=lists:nth(N+1,Chunks),
        loom_pg_stage:verify_chunk(P,N,maps:get(<<"sha256">>,Desc),maps:get(<<"rows">>,Desc),maps:get(<<"bytes">>,Desc)),
        loom_pg_project:counters(P,M,true),
        case N of 0->lists:foreach(fun(V)->
            Instance=base64:decode(maps:get(<<"id">>,V)),
            lists:foreach(fun(Key)->
                Setting=loom_pg_read:get(P,Instance,capacity_controls,Key),
                loom_pg_semantics:record(P,Instance,capacity_controls,Setting)
            end,[local_workers,operation_budget,outstanding_operations])
        end,maps:get(<<"instances">>,M));_->ok end,
        {ok,_,Rows}=loom_pg_stage:q(P,"SELECT payload FROM loom_stage.rows WHERE chunk_number=$1 ORDER BY row_number",[N]),
        Counts=lists:foldl(fun({Raw},Acc)->verify(P,M,Raw,Acc) end,#{core_records=>0,original_import_receipts=>0,host_rows=>0,logical=>#{}},Rows),
        {ok,_,Receipts}=loom_pg_stage:q(P,"SELECT phase,digest,row_count FROM loom_stage.projection_chunks WHERE chunk_number=$1 ORDER BY phase",[N]),
        Expected=lists:sort([{atom_to_binary(T),maps:get(<<"sha256">>,Desc),case T of
            counters when N=:=0->length(maps:get(<<"instances">>,M));
            counters->0;_->maps:get(T,maps:get(logical,Counts),0) end}||T<-loom_pg_project:phases()]),
        loom_pg_stage:need(Receipts=:=Expected,corrupt_projection),
        (maps:remove(logical,Counts))#{chunk=>N,manifest_sha256=>Hash,engine_preflight=><<"passed">>,state=><<"importing">>,
            activation_ready=>false,host_authority=><<"pending">>,public_view_comparison=><<"pending">>,
            host_migrations_required=>map_size(maps:get(<<"host_migrations">>,M))}.
verify(P,M,Raw,Acc)->
    case loom_pg_archive:envelope(Raw) of
        {<<"loom_scoped_records">>,[[<<"t">>,[Inst,[<<"a">>,Name],_]],_,Tagged]}->
            [T]=[T||T<-loom_pg_project:phases(),atom_to_binary(T)=:=Name],
            1=loom_pg_project:project(P,M,T,Raw,true),
            I=loom_pg_archive:decode(Inst),R=loom_pg_archive:decode(Tagged),
            loom_pg_semantics:record(P,I,T,R),
            Logical=maps:get(logical,Acc),
            Acc#{core_records:=maps:get(core_records,Acc)+1,logical:=Logical#{T=>maps:get(T,Logical,0)+1}};
        {<<"loom_import_receipts">>,[Inst,Digest,Receipt]}->
            I=loom_pg_archive:decode(Inst),D=loom_pg_archive:decode(Digest),R=loom_pg_archive:decode(Receipt),
            loom_pg_semantics:provenance(P,I,D,R),
            Acc#{original_import_receipts:=maps:get(original_import_receipts,Acc)+1};
        {Name,_}->
            case maps:is_key(Name,maps:get(<<"host_migrations">>,M)) of
                true->Acc#{host_rows:=maps:get(host_rows,Acc)+1};false->Acc end
    end.
