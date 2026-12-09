%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Host-configured content-addressed archive. Paths never come from API commands.
-module(loom_archive_files).
-include_lib("kernel/include/file.hrl").
-export([put/3,get/2,gc_preview/3,gc_delete/2]).
put(Hash,Bytes,Opts)->
    case hash(Bytes)=:=Hash of
        false->{error,archive_corrupt};
        true->
            Path=path(Hash,Opts),ok=filelib:ensure_dir(Path),ok=owner(Opts),
            Temp=Path++".tmp-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12),lowercase)),
            case file:open(Temp,[write,binary,exclusive,raw]) of
                {ok,F}->
                    try
                        ok=file:write(F,Bytes),ok=file:sync(F),ok=file:close(F),
                        case file:make_link(Temp,Path) of
                            ok->ok;
                            {error,eexist}->case get(Hash,Opts) of {ok,Bytes}->ok;_-> {error,archive_corrupt} end;
                            Error->Error
                        end
                    after file:close(F),file:delete(Temp) end;
                Error->Error
            end
    end.
get(Hash,Opts)->
    Path=path(Hash,Opts),
    case file:read_file_info(Path) of
        {ok,Info} when element(2,Info)=<4194304 ->
            case file:read_file(Path) of
                {ok,B}->case hash(B)=:=Hash of true->{ok,B};false->{error,archive_corrupt} end;
                Error->Error
            end;
        _->{error,archive_unavailable}
    end.
path(Hash,#{directory:=Dir}) when is_binary(Hash),byte_size(Hash)=:=64 ->
    match=re:run(Hash,<<"^[a-f0-9]{64}$">>,[{capture,none}]),
    filename:join(unicode:characters_to_list(Dir),binary_to_list(Hash)).
hash(B)->binary:encode_hex(crypto:hash(sha256,B),lowercase).

owner(#{directory:=Dir,instance_id:=Id})->
    P=filename:join(Dir,".loom-owner"),
    case file:read_file(P) of
        {ok,Id}->ok;
        {ok,_}->error({loom_lifecycle,archive_owner_conflict});
        {error,enoent}->case file:list_dir(Dir) of
            {ok,[]}->case file:open(P,[write,binary,exclusive]) of
                {ok,F}->try ok=file:write(F,Id),ok=file:sync(F) after file:close(F) end;
                _->error({loom_lifecycle,archive_owner_conflict}) end;
            _->ok %% Legacy directories remain usable but cannot opt into GC.
        end;
        _->error({loom_lifecycle,archive_unavailable})
    end;
owner(_)->ok.
gc_preview(#{directory:=Dir,instance_id:=Id},Live,#{after_id:=After,limit:=Limit,min_age_ms:=Age}) ->
    case file:read_file(filename:join(Dir,".loom-owner")) of
        {ok,Id}->
            {ok,Names}=file:list_dir(Dir),
            case length(Names)=<10000 of true->ok;false->error({loom_store,query_limit_exceeded}) end,
            Page=lists:sublist(lists:sort([list_to_binary(N)||N<-Names,list_to_binary(N)>After,N=/=".loom-owner"]),Limit),
            Now=loom_clock:now_ms(),
            Candidates=[#{object=>N,size=>Size,modified=>M} || N<-Page,valid_object(N),not lists:member(N,Live),
                {ok,#file_info{type=regular,size=Size,mtime=M}}<-[file:read_link_info(filename:join(Dir,N),[{time,posix}])],
                M*1000+Age=<Now],
            Next=case Page of []->null;_->lists:last(Page) end,
            {ok,#{schema_version=>1,candidates=>Candidates,next_after=>Next,digest=>loom_lifecycle:digest({Candidates,Next})}};
        _->{error,archive_owner_required}
    end.
gc_delete(#{directory:=Dir,instance_id:=Id},Candidates)->
    %% A resumed plan must revalidate ownership too: deployment configuration or
    %% the directory may have changed since its preview was committed.
    case file:read_file(filename:join(Dir,".loom-owner")) of
        {ok,Id}->ok;
        _->error({loom_lifecycle,archive_owner_required})
    end,
    lists:foreach(fun(#{object:=N,size:=Size,modified:=M})->
        true=valid_object(N),P=filename:join(Dir,N),
        case file:read_link_info(P,[{time,posix}]) of
            {error,enoent}->ok;
            {ok,#file_info{type=regular,size=Size,mtime=M}}->ok=file:delete(P);
            _->error({loom_lifecycle,stale_revision})
        end
    end,Candidates),ok.
valid_object(N)->re:run(N,<<"^[a-f0-9]{64}(\\.tmp-[a-f0-9]{24})?$">>,[{capture,none}])=:=match.
