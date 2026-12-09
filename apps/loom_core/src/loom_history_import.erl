%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Historical calls never create executable workflow records.
-module(loom_history_import).
-include_lib("loom_store/include/loom_store.hrl").
-export([run/5, valid_rows/1]).

run(import_open,S,Sc,Cmd,_) ->
    Id=maps:get(batch_id,Cmd),
    case get(S,Sc,batch,Id) of
        none ->
            D=#{batch_id=>Id,source=>maps:get(source,Cmd),unit_version=>maps:get(unit_version,Cmd),
                expected_rows=>maps:get(expected_rows,Cmd),chunks=>#{},rows=>[],state=>staging},
            put(S,Sc,batch,Id,D),{ok,public(D)};
        D ->
            case maps:with([source,unit_version,expected_rows],D)=:=maps:with([source,unit_version,expected_rows],Cmd) of
                true->{ok,public(D)};false->err(idempotency_conflict)
            end
    end;
run(import_chunk,S,Sc,Cmd,_) ->
    with_batch(S,Sc,Cmd,fun(D)->
        Rows=maps:get(rows,Cmd), Chunk=maps:get(chunk_id,Cmd), Hash=loom_lifecycle:digest(Rows),
        Chunks=maps:get(chunks,D),
        case maps:find(Chunk,Chunks) of
            {ok,Hash}->{ok,public(D)};
            {ok,_}->err(idempotency_conflict);
            error ->
                All=maps:get(rows,D)++Rows,
                Ids=[maps:get(call_id,R)||R<-All],
                case maps:get(state,D)=:=staging andalso length(All)=<maps:get(expected_rows,D)
                        andalso map_size(Chunks)<64 andalso length(lists:usort(Ids))=:=length(Ids) of
                    false->err(import_conflict);
                    true->Next=D#{rows=>All,chunks=>Chunks#{Chunk=>Hash}},
                        put(S,Sc,batch,maps:get(batch_id,Cmd),Next),{ok,public(Next)}
                end
        end
    end);
run(import_preview,S,Sc,Cmd,_) ->
    with_batch(S,Sc,Cmd,fun(D)->preview(S,Sc,D) end);
run(import_activate,S,Sc,Cmd,_) ->
    with_batch(S,Sc,Cmd,fun(D)->
        case preview(S,Sc,D) of
            {ok,#{digest:=Hash,conflicts:=[],complete:=true}=View} ->
                case maps:get(digest,Cmd)=:=Hash of
                    false->err(stale_revision);
                    true ->
                        New=maps:get(new_rows,View),
                        Counts=loom_store_lifecycle:account_counts(S,Sc),Policy=loom_lifecycle:policy(S,Sc),
                        case maps:get(history_rows,Counts)+New=<maps:get(max_history_rows,Policy) andalso
                                maps:get(lifecycle_rows,Counts)+New+1=<maps:get(max_lifecycle_rows,Policy) of
                            false->err(quota_exceeded);
                            true ->
                                lists:foreach(fun(Row)->
                                    Id=maps:get(call_id,Row),
                                    case get(S,Sc,history,Id) of
                                        none->put(S,Sc,history,Id,(entry(D,Row))#{activated=>true,revision=>0,corrections=>[]});
                                        _->ok
                                    end
                                end,maps:get(rows,D)),
                                Next=D#{state=>activated},put(S,Sc,batch,maps:get(batch_id,D),Next),{ok,public(Next)}
                        end
                end;
            {ok,_}->err(import_conflict);
            Error->Error
        end
    end);
run(history_correct,S,Sc,Cmd,C) ->
    Id=maps:get(call_id,Cmd),
    case get(S,Sc,history,Id) of
        #{accounting_included:=false}->err(retired_call);
        #{revision:=Rev,corrections:=History}=D ->
            case maps:get(expected_revision,Cmd)=:=Rev andalso length(History)<32 of
                false->err(stale_revision);
                true->Correction=(maps:with([command_id,microunits,tokens,receipt_ref],Cmd))#{
                    previous_microunits=>maps:get(microunits,D),previous_tokens=>maps:get(tokens,D),
                    actor_id=>maps:get(id,maps:get(actor,C)),at_unix_ms=>loom_clock:now_ms()},
                    Next=D#{revision=>Rev+1,microunits=>maps:get(microunits,Cmd),tokens=>maps:get(tokens,Cmd),
                        corrections=>History++[Correction]},put(S,Sc,history,Id,Next),{ok,history_public(Next)}
            end;
        _->err(not_found)
    end;
run(history_list,S,Sc,Cmd,_) ->
    Rows=loom_store_lifecycle:page(S,Sc,history,maps:get(after_id,Cmd),maps:get(limit,Cmd)),
    {ok,#{schema_version=>1,entries=>[history_public(D)||#lifecycle{data=D}<-Rows],next_after=>next(Rows)}}.

preview(S,Sc,D) ->
    Rows=maps:get(rows,D),
    {New,Duplicates,Conflicts}=lists:foldl(fun(R,{N,Du,Co})->
        Id=maps:get(call_id,R),Existing=get(S,Sc,history,Id),
        Native=loom_store:get(S,usage_calls,{Sc,Id}),
        case {Existing,Native} of
            {none,{error,not_found}}->{N+1,Du,Co};
            {#{original:=Original},{error,not_found}} ->
                case Original=:=maps:get(original,entry(D,R)) of
                    true->{N,Du+1,Co};false->{N,Du,[Id|Co]}
                end;
            _->{N,Du,[Id|Co]}
        end
    end,{0,0,[]},Rows),
    {ok,(public(D))#{digest=>loom_lifecycle:digest(maps:with([source,unit_version,expected_rows,rows],D)),
        complete=>length(Rows)=:=maps:get(expected_rows,D),new_rows=>New,duplicate_rows=>Duplicates,
        conflicts=>lists:reverse(Conflicts)}}.

entry(D,R) ->
    Original=R#{source=>maps:get(source,D),unit_version=>maps:get(unit_version,D)},
    R#{source=>maps:get(source,D),unit_version=>maps:get(unit_version,D),original=>Original}.
history_public(D)->
    Corrections=[(maps:without([receipt_ref],C))#{receipt_digest=>loom_lifecycle:digest(maps:get(receipt_ref,C))}||C<-maps:get(corrections,D)],
    (maps:without([original,receipt_ref,corrections],D))#{
        original=>maps:without([receipt_ref],maps:get(original,D)),corrections=>Corrections}.
public(D)->(maps:with([batch_id,source,unit_version,expected_rows,state],D))#{schema_version=>1,
    received_rows=>length(maps:get(rows,D)),received_chunks=>map_size(maps:get(chunks,D))}.
with_batch(S,Sc,Cmd,F)->case get(S,Sc,batch,maps:get(batch_id,Cmd)) of none->err(not_found);D->F(D) end.
get(S,Sc,K,I)->loom_store_lifecycle:get(S,Sc,K,I).
put(S,Sc,K,I,D)->loom_store_lifecycle:put(S,Sc,K,I,D).
err(C)->loom_workflow:error_result(C).
next([])->null;
next(Rows)->{_,_,Id}=(lists:last(Rows))#lifecycle.id,Id.
valid_rows(L) when is_list(L),length(L)>0,length(L)=<64 ->
    lists:all(fun(R) when is_map(R)->
        lists:sort(maps:keys(R))=:=lists:sort([call_id,microunits,tokens,receipt_ref]) andalso
        loom_lifecycle:id(maps:get(call_id,R)) andalso loom_lifecycle:id(maps:get(receipt_ref,R)) andalso
        units(maps:get(microunits,R)) andalso units(maps:get(tokens,R));(_)->false end,L);
valid_rows(_)->false.
units(null)->true;
units(N)->is_integer(N) andalso N>=0 andalso N=<9007199254740991.
