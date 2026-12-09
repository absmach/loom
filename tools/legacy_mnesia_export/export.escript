#!/usr/bin/env escript
%%! +S 2:2
%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

-mode(compile).
-include_lib("kernel/include/file.hrl").
-define(PIN, <<"adaa9f7c77dd732fc5bd2808b8b987811c61882c">>).
-define(MAX_ROW, 67108864).
-define(CHUNK_BYTES, 8388608).

main([Source, Output, HostFile]) ->
    try
        "29" = erlang:system_info(otp_release),
        false = mnesia:system_info(is_running) =:= yes,
        {ok,#file_info{type=regular,size=HostSize}}=file:read_link_info(HostFile),
        true=HostSize=<1048576,
        {ok, HostBytes} = file:read_file(HostFile),
        true = byte_size(HostBytes) =< 1048576,
        Hosts = json:decode(HostBytes),
        true = is_map(Hosts) andalso map_size(Hosts) =< 1024,
        maps:foreach(fun(K,V) ->
            true = is_binary(K) andalso is_binary(V) andalso byte_size(V)>0 andalso byte_size(V)=<256,
            false = reserved(K)
        end, Hosts),
        Before = hash_file(Source),
        ok = file:make_dir(Output),
        ok = file:change_mode(Output, 8#700),
        State = #{output=>Output, hosts=>Hosts, tables=>#{}, instances=>#{}, counters=>#{},
            floors=>#{}, readiness=>#{}, logical_counts=>#{}, scopes=>#{}, chunks=>[], rows=>[], bytes=>0, count=>0, number=>0,
            hash=>crypto:hash_init(sha256)},
        {ok, S0} = mnesia:traverse_backup(Source, mnesia_backup, unused, read_only, fun checked_visit/2, State),
        case maps:find(rejection,S0) of {ok,Code}->throw({export_error,Code});error->ok end,
        S = flush(S0),
        ok = validate(S),
        Before = hash_file(Source),
        Tables = [maps:without([atom_name], T) || {_,T} <- lists:sort(maps:to_list(maps:get(tables,S)))],
        Instances = [#{id=>base64:encode(I), schema_version=>9,
            counter=>maps:get(I,maps:get(counters,S),0), allocated_floor=>maps:get(I,maps:get(floors,S),0)}
            || I <- lists:sort(maps:keys(maps:get(instances,S)))],
        Manifest = #{format=><<"loom-mnesia-export-v1">>, source_schema=>9, legacy_revision=>?PIN,
            source_sha256=>Before, exporter_sha256=>hash_file(escript:script_name()),
            codec=><<"loom-legacy-term-v1">>, max_row_bytes=>?MAX_ROW,
            tables=>Tables, instances=>Instances, host_migrations=>Hosts,
            logical_counts=>[#{instance=>base64:encode(I),table=>atom_to_binary(T,utf8),rows=>N}
                || {{I,T},N}<-lists:sort(maps:to_list(maps:get(logical_counts,S)))],
            scopes=>[#{instance=>base64:encode(I),value=>V}
                || {{I,_},V}<-lists:sort(maps:to_list(maps:get(scopes,S)))],
            chunks=>lists:reverse(maps:get(chunks,S)), row_count=>maps:get(count,S),
            content_sha256=>hex(crypto:hash_final(maps:get(hash,S)))},
        Bytes = iolist_to_binary(json:encode(Manifest)),
        true = byte_size(Bytes)=<8388608,
        ok = save(filename:join(Output,"manifest.json"),Bytes),
        %% Written last: absence of this seal means the export is incomplete.
        Seal=hex(crypto:hash(sha256,Bytes)),
        ok = save(filename:join(Output,"manifest.sha256"),Seal),
        io:format("Manifest SHA-256: ~s~n",[Seal]),
        false = mnesia:system_info(is_running) =:= yes,
        io:format("Export complete: ~b tables, ~b instances, ~b rows~n",
            [length(Tables),length(Instances),maps:get(count,S)])
    catch throw:{export_error,Code0} ->
        io:format(standard_error,"Export rejected: ~s. No complete bundle was published.~n",[Code0]),halt(1);
        _:_ ->
        %% Never include source terms, host credentials or backup exception text.
        io:format(standard_error,"Export rejected; no sealed bundle may be used unless verification passes.~n",[]),
        halt(1)
    end;
main(_) ->
    io:format(standard_error,"Usage: export.escript SOURCE.backup NEW_BUNDLE_DIR HOST_TABLES.json~n",[]), halt(2).

checked_visit(_,S=#{rejection:=_})->{[],S};
checked_visit(R,S)->
    try visit(R,S) catch
        error:unsupported_schema->{[],S#{rejection=>unsupported_source_schema}};
        error:invalid_scoped_record->{[],S#{rejection=>invalid_scoped_record}};
        error:unsupported_backup_item->{[],S#{rejection=>unsupported_backup_item}};
        throw:{export_error,C}->{[],S#{rejection=>C}};
        _:_->{[],S#{rejection=>invalid_source_record_or_layout}}
    end.
ensure(true,_)->ok;
ensure(false,C)->throw({export_error,C}).

visit({schema,T,Props}, S=#{tables:=Tables}) when is_atom(T), is_list(Props) ->
    true = map_size(Tables)<1024,
    Name=atom_to_binary(T,utf8), false=maps:is_key(Name,Tables),
    Type=proplists:get_value(type,Props), Record=proplists:get_value(record_name,Props),
    Attributes=proplists:get_value(attributes,Props),
    true=is_atom(Record), true=is_list(Attributes),
    Class=classification(Name,maps:get(hosts,S)),
    case T of
        schema -> ok;
        _ -> true=lists:member(Type,[set,ordered_set]),
             true=proplists:get_value(disc_copies,Props,[])=/=[] orelse
                  proplists:get_value(disc_only_copies,Props,[])=/=[]
    end,
    case layout(T) of
        none -> ok;
        {Record,Attributes,Type} -> ok
    end,
    true=erlang:external_size(Props)=<1048576,
    {Encoded,_}=enc(Props,0,4000000),
    Meta=#{name=>Name,record_name=>atom_to_binary(Record,utf8),
        attributes=>[atom_to_binary(A,utf8)||A<-Attributes],type=>atom_to_binary(Type,utf8),
        classification=>Class,definition=>Encoded,row_count=>0},
    {[],S#{tables=>Tables#{Name=>Meta}}};
visit(R,S=#{tables:=Tables}) when is_tuple(R),tuple_size(R)>=2 ->
    T=element(1,R), Name=atom_to_binary(T,utf8), Meta=maps:get(Name,Tables),
    true=tuple_size(R)=:=length(maps:get(attributes,Meta))+1,
    ensure(maps:get(classification,Meta)=/= <<"unsupported">>,unclassified_nonempty_table),
    S1=inventory(T,R,S),
    true=erlang:external_size(R)=< ?MAX_ROW,
    {Tagged,_}=enc(R,0,4000000),
    Line=iolist_to_binary([json:encode([<<"loom-legacy-term-v1">>,Tagged]),$\n]),
    true=byte_size(Line)=< ?MAX_ROW,
    Current=case maps:get(bytes,S1)+byte_size(Line)>?CHUNK_BYTES orelse length(maps:get(rows,S1))>=128 of
        true->flush(S1);false->S1 end,
    New=Current#{rows=>[Line|maps:get(rows,Current)],bytes=>maps:get(bytes,Current)+byte_size(Line),
        count=>maps:get(count,Current)+1,hash=>crypto:hash_update(maps:get(hash,Current),Line),
        tables=>Tables#{Name=>Meta#{row_count=>maps:get(row_count,Meta)+1}}},
    {[],New};
visit(_,_) -> error(unsupported_backup_item).

inventory(loom_scoped_schemas,{_,I,9},S=#{instances:=Is}) ->
    id(I), true=map_size(Is)<4096, false=maps:is_key(I,Is), S#{instances=>Is#{I=>9}};
inventory(loom_scoped_schemas,_,_) -> error(unsupported_schema);
inventory(loom_scoped_counters,{_,I,N},S=#{counters:=Cs}) ->
    id(I), true=is_integer(N) andalso N>=0 andalso N=<9007199254740991,
    false=maps:is_key(I,Cs), true=map_size(Cs)<4096, S#{counters=>Cs#{I=>N}};
inventory(loom_scoped_records,{_,{I,T,K},{I,T},R},S=#{floors:=Fs}) ->
    id(I), {Tag,Size}=logical(T), true=is_tuple(R) andalso tuple_size(R)=:=Size,
    Tag=element(1,R), K=element(2,R),
    true=map_size(Fs)<4096 orelse maps:is_key(I,Fs),
    N=case {T,K} of
        {events,V} when is_integer(V),V>0 -> V;
        {executions,<<"execution-",Rest/binary>>} -> binary_to_integer(Rest);
        _ -> 0
    end,
    Counts=maps:get(logical_counts,S), Scopes=maps:get(scopes,S),
    NewScopes=case T of
        projects ->
            Context=maps:get(context,maps:get(workflow,element(6,R))),
            {Scope,_}=enc(maps:get(scope,Context),0,4000000),
            ScopeKey={I,iolist_to_binary(json:encode(Scope))},
            true=map_size(Scopes)<8192 orelse maps:is_key(ScopeKey,Scopes),
            Scopes#{ScopeKey=>Scope};
        _->Scopes
    end,
    S#{floors=>Fs#{I=>max(N,maps:get(I,Fs,0))},scopes=>NewScopes,
       logical_counts=>Counts#{{I,T}=>maps:get({I,T},Counts,0)+1}};
inventory(loom_scoped_records,_,_) -> error(invalid_scoped_record);
inventory(T,{_,{I,ready},V},S=#{readiness:=Rs}) when
        T=:=loom_workflow_index;T=:=loom_execution_index;T=:=loom_finish_index ->
    id(I), true=map_size(Rs)<12288, false=maps:is_key({I,T},Rs), S#{readiness=>Rs#{{I,T}=>V}};
inventory(_,_,S) -> S.

validate(#{tables:=Ts,instances:=Is,counters:=Cs,floors:=Fs,readiness:=Rs,hosts:=Hs}) ->
    true=map_size(Is)>0,
    [true=maps:is_key(atom_to_binary(T,utf8),Ts) || T<-[loom_scoped_records,loom_scoped_schemas,
        loom_scoped_counters,loom_workflow_index,loom_execution_index,loom_finish_index]],
    [true=maps:is_key(T,Ts) || T<-maps:keys(Hs)],
    [true=maps:is_key(I,Is) || I<-maps:keys(Cs)++maps:keys(Fs)++[I || {I,_}<-maps:keys(Rs)]],
    maps:foreach(fun(I,9)->
        true=maps:get(I,Cs,0)>=maps:get(I,Fs,0),
        2=maps:get({I,loom_workflow_index},Rs),
        3=maps:get({I,loom_execution_index},Rs),
        4=maps:get({I,loom_finish_index},Rs)
    end,Is), ok.

layout(loom_scoped_records)->{loom_scoped_record,[key,namespace,value],set};
layout(loom_scoped_counters)->{loom_scoped_counter,[key,value],set};
layout(loom_scoped_schemas)->{loom_scoped_schema,[key,version],set};
layout(loom_workflow_index)->{loom_workflow_index,[key,value],ordered_set};
layout(loom_execution_index)->{loom_execution_index,[key,value],ordered_set};
layout(loom_finish_index)->{loom_finish_index,[key,value],ordered_set};
layout(loom_import_receipts)->{loom_import_receipt,[instance_id,digest,receipt],set};
layout(_)->none.
logical(projects)->{project,6}; logical(tasks)->{task,11};
logical(executions)->{execution,13}; logical(events)->{event,7};
logical(notifications)->{notification,10}; logical(cost_ledger)->{cost_ledger_entry,3};
logical(activity)->{activity,3}; logical(bulk_commands)->{bulk_command,3};
logical(capacity_controls)->{capacity_control,3}; logical(workflow_schedules)->{workflow_schedule,3};
logical(schedule_commands)->{schedule_command,3}; logical(schedule_occurrences)->{schedule_occurrence,3}.
classification(<<"schema">>,_)-> <<"schema">>;
classification(N,Hs)->
    case [T || T<-[loom_scoped_records,loom_scoped_counters,loom_scoped_schemas,
        loom_workflow_index,loom_execution_index,loom_finish_index,loom_import_receipts],atom_to_binary(T,utf8)=:=N] of
        [_]-> <<"loom">>;
        []->case maps:is_key(N,Hs) of true-> <<"host">>;false-> <<"unsupported">> end
    end.
reserved(<<"loom_",_/binary>>)->true;
reserved(<<"schema">>)->true;
reserved(_)->false.
id(I)->true=is_binary(I) andalso byte_size(I)>0 andalso byte_size(I)=<256,ok.

flush(S=#{rows:=[]})->S;
flush(S=#{output:=Out,rows:=Rows,number:=N,chunks:=Chunks})->
    true=N<100000,
    Bytes=iolist_to_binary(lists:reverse(Rows)),
    Name=iolist_to_binary(io_lib:format("chunk-~6..0B.jsonl",[N])),
    ok=save(filename:join(Out,binary_to_list(Name)),Bytes),
    Chunk=#{name=>Name,sha256=>hex(crypto:hash(sha256,Bytes)),bytes=>byte_size(Bytes),rows=>length(Rows)},
    S#{rows=>[],bytes=>0,number=>N+1,chunks=>[Chunk|Chunks]}.
save(Path,B)->
    {ok,F}=file:open(Path,[write,binary,exclusive]),
    try ok=file:change_mode(Path,8#600),ok=file:write(F,B),ok=file:sync(F)
    after file:close(F) end.
hash_file(Path)->
    {ok,#file_info{type=regular}}=file:read_link_info(Path),
    {ok,F}=file:open(Path,[read,binary,raw]),
    try hash_read(F,crypto:hash_init(sha256)) after file:close(F) end.
hash_read(F,H)->case file:read(F,1048576) of
    eof->hex(crypto:hash_final(H));{ok,B}->hash_read(F,crypto:hash_update(H,B)) end.
hex(B)->binary:encode_hex(B,lowercase).

%% Archive-only tagged terms. The reader never creates atoms or executable terms.
%% Separate from SQL's per-row codec: accumulated legacy histories may exceed 4 MiB.
enc(_,D,N) when D>64;N<1->error(archive_limit);
enc(V,_,N) when is_binary(V)->{[<<"b">>,base64:encode(V)],N-1};
enc(V,_,N) when is_atom(V)->{[<<"a">>,atom_to_binary(V,utf8)],N-1};
enc(V,_,N) when is_integer(V),V>= -9007199254740991,V=<9007199254740991->{[<<"i">>,V],N-1};
enc(V,_,N) when is_integer(V)->B=integer_to_binary(V),true=byte_size(B)=<1024,{[<<"z">>,B],N-1};
enc(V,_,N) when is_float(V)->{[<<"f">>,float_to_binary(V,[short])],N-1};
enc(V,D,N) when is_tuple(V)->{L,R}=enc_list(tuple_to_list(V),D+1,N-1),{[<<"t">>,L],R};
enc(V,D,N) when is_list(V)->{L,R}=enc_list(V,D+1,N-1),{[<<"l">>,L],R};
enc(V,D,N) when is_map(V)->{L,R}=enc_list(lists:sort(maps:to_list(V)),D+1,N-1),{[<<"m">>,L],R}.
enc_list([],_,N)->{[],N};
enc_list([H|T],D,N)->{A,N1}=enc(H,D,N),{B,N2}=enc_list(T,D,N1),{[A|B],N2}.
