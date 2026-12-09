%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Admin-only archive staging. No activation, native term decoding or dispatch.
-module(loom_pg_stage).
-export([install/1, register/4, chunk/4, status/2]).
%% Private offline transaction boundary shared only with the projection tool.
-export([protect/1,tx/3,q/3,check/1,catalog/1,catalog/2,locked/2,guard/3,verify_chunk/5,hash/1,need/2,progress/2]).
-define(MAX_CHUNK,67108864).

install(Config) -> protect(fun()->
    {ok,#{schema_version:=9}}=loom_pg_migrations:check(Config),
    {ok,Sql}=file:read_file(filename:join(filename:dirname(code:which(?MODULE)),"0001_staging.sql")),
    tx(Config,write,fun(P)->
        q(P,"SELECT pg_advisory_xact_lock(74219931005)",[]),
        case q(P,"SELECT to_regnamespace('loom_stage')::text",[]) of
            {ok,_,[{null}]} ->
                Results=epgsql:squery(P,Sql),
                need(is_list(Results) andalso lists:all(fun(R)->case R of {ok,_,_}->true;_->false end end,Results),install_failed),
                {ok,1}=q(P,"INSERT INTO loom_stage.version VALUES (1,$1,$2)",[hash(Sql),catalog(P)]);
            _->ok
        end,
        check(P), #{schema_version=>1}
    end)
end).

register(Config,Id,Bytes,Expected) -> protect(fun()->
    valid_id(Id), M=manifest(Bytes,Expected),
    {ok,#{schema_version:=9}}=loom_pg_migrations:check(Config),
    tx(Config,write,fun(P)->
        check(P),
        %% Serialize registration with competing importers. Runtime initialization
        %% is excluded while checking and reserving the entire fresh target.
        q(P,"SELECT pg_advisory_xact_lock(74219931005)",[]),
        case q(P,"SELECT migration_id,manifest_sha256,manifest FROM loom_stage.bundle FOR UPDATE",[]) of
            {ok,_,[]} ->
                empty_target(P),
                {ok,1}=q(P,"INSERT INTO loom_stage.bundle(migration_id,manifest_sha256,manifest) VALUES ($1,$2,$3)",[Id,Expected,Bytes]),
                {ok,Payload}=loom_pg_codec:encode(#{migration_id=>Id,manifest_sha256=>Expected}),
                lists:foreach(fun(I)->
                    {ok,1}=q(P,"INSERT INTO loom.instances(instance_id,activation,payload) VALUES ($1,'importing',$2)",[I,Payload]),
                    {ok,1}=q(P,"INSERT INTO loom.import_receipts(instance_id,migration_id,source_digest,state,payload) VALUES ($1,$2,$3,'importing',$4)",
                        [I,Id,maps:get(<<"source_sha256">>,M),Payload])
                end,instances(M));
            {ok,_,[{Id,Expected,Bytes}]} -> ok;
            _->fail(import_conflict)
        end,
        guard(P,Id,M), progress(P,M)
    end)
end).

chunk(Config,Id,Number,Bytes) -> protect(fun()->
    valid_id(Id), need(is_integer(Number) andalso Number>=0 andalso Number<100000,invalid_chunk),
    need(is_binary(Bytes) andalso byte_size(Bytes)>0 andalso byte_size(Bytes)=< ?MAX_CHUNK,invalid_chunk),
    tx(Config,write,fun(P)->
        check(P), M=locked(P,Id), guard(P,Id,M),
        Chunks=maps:get(<<"chunks">>,M), need(Number<length(Chunks),invalid_chunk),
        Descriptor=lists:nth(Number+1,Chunks),
        Digest=maps:get(<<"sha256">>,Descriptor), Size=maps:get(<<"bytes">>,Descriptor), Count=maps:get(<<"rows">>,Descriptor),
        need(hash(Bytes)=:=Digest andalso byte_size(Bytes)=:=Size,chunk_mismatch),
        Parts=binary:split(Bytes,<<"\n">>,[global]),
        need(lists:last(Parts)=:= <<>> andalso length(Parts)=:=Count+1,chunk_mismatch),
        Rows=lists:droplast(Parts), need(lists:all(fun(B)->byte_size(B)>0 end,Rows),invalid_chunk),
        case q(P,"SELECT digest,row_count,byte_count FROM loom_stage.chunks WHERE chunk_number=$1",[Number]) of
            {ok,_,[]} ->
                {ok,1}=q(P,"INSERT INTO loom_stage.chunks(chunk_number,digest,row_count,byte_count) VALUES ($1,$2,$3,$4)",[Number,Digest,Count,Size]),
                lists:foreach(fun({N,B})->
                    {ok,1}=q(P,"INSERT INTO loom_stage.rows(chunk_number,row_number,payload) VALUES ($1,$2,$3)",[Number,N,<<B/binary,"\n">>])
                end,lists:zip(lists:seq(0,Count-1),Rows)),
                {ok,1}=q(P,"UPDATE loom_stage.bundle SET staged_chunks=staged_chunks+1,staged_rows=staged_rows+$1,staged_bytes=staged_bytes+$2",[Count,Size]);
            {ok,_,[{Digest,Count,Size}]} -> verify_chunk(P,Number,Digest,Count,Size);
            _->fail(chunk_conflict)
        end,
        progress(P,M)
    end)
end).

status(Config,Id) -> protect(fun()->
    valid_id(Id),
    tx(Config,read,fun(P)->
        check(P),
        {ok,_,Rows}=q(P,"SELECT migration_id,manifest,manifest_sha256 FROM loom_stage.bundle",[]),
        M=case Rows of [{Id,B,H}]->manifest(B,H);_->fail(import_not_found) end,
        guard(P,Id,M),progress(P,M)
    end)
end).

locked(P,Id)->
    case q(P,"SELECT migration_id,manifest,manifest_sha256 FROM loom_stage.bundle FOR UPDATE",[]) of
        {ok,_,[{Id,B,H}]}->manifest(B,H);
        _->fail(import_not_found)
    end.
verify_chunk(P,N,Digest,Count,Size)->
    {ok,_,Rows}=q(P,"SELECT row_number,payload FROM loom_stage.rows WHERE chunk_number=$1 ORDER BY row_number",[N]),
    need([I||{I,_}<-Rows]=:=lists:seq(0,Count-1),corrupt_staging),
    {H,Bytes}=lists:foldl(fun({_,B},{Acc,S})->{crypto:hash_update(Acc,B),S+byte_size(B)} end,
        {crypto:hash_init(sha256),0},Rows),
    need(hex(crypto:hash_final(H))=:=Digest andalso Bytes=:=Size,corrupt_staging).
progress(P,M)->
    {ok,_,[{C,R,B}]}=q(P,"SELECT staged_chunks,staged_rows,staged_bytes FROM loom_stage.bundle",[]),
    #{state=><<"importing">>,staged_chunks=>C,staged_rows=>R,staged_bytes=>B,
      total_chunks=>length(maps:get(<<"chunks">>,M)),total_rows=>maps:get(<<"row_count">>,M),
      activation_ready=>false}.
guard(P,Id,M)->
    {ok,_,Rows}=q(P,"SELECT instance_id,activation,owner_epoch,owner_backend_pid FROM loom.instances ORDER BY instance_id",[]),
    need(Rows=:=[{I,<<"importing">>,0,null}||I<-instances(M)],target_changed),
    {ok,_,Receipts}=q(P,"SELECT instance_id,migration_id,source_digest,state FROM loom.import_receipts ORDER BY instance_id",[]),
    need(Receipts=:=[{I,Id,maps:get(<<"source_sha256">>,M),<<"importing">>}||I<-instances(M)],target_changed).
empty_target(P)->
    {ok,_,[{OtherTables}]}=q(P,"SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace "
        "WHERE n.nspname NOT IN ('loom','loom_stage','information_schema') AND left(n.nspname,3)<>'pg_' "
        "AND c.relkind IN ('r','p','m','f','S')",[]),
    need(OtherTables=:=0,target_not_empty),
    {ok,_,Tables}=q(P,"SELECT tablename FROM pg_tables WHERE schemaname='loom' AND tablename<>'schema_migrations' ORDER BY tablename",[]),
    Names=[begin
        {match,_}=re:run(T,"^[a-z_]+$"),binary_to_list(T)
    end || {T}<-Tables],
    %% Lock all workflow/helper roots and children before looking for data.
    lists:foreach(fun(T)->q(P,["LOCK TABLE loom.",T," IN ACCESS EXCLUSIVE MODE"],[]) end,Names),
    lists:foreach(fun(T)->
        {ok,_,[{HasRows}]}=q(P,["SELECT EXISTS(SELECT 1 FROM loom.",T,")"],[]),need(not HasRows,target_not_empty)
    end,Names).

%% Only the schema owner (or its explicitly assumed role) can use this tool.
%% Runtime grants affect loom, never loom_stage; no PUBLIC access is granted.
check(P)->
    {ok,_,[{Owner}]}=q(P,"SELECT pg_get_userbyid(nspowner)=current_user FROM pg_namespace WHERE nspname='loom_stage'",[]),
    need(Owner,forbidden),
    {ok,_,[{ExtraSchemaGrants}]}=q(P,"SELECT count(*) FROM pg_namespace n, "
        "LATERAL aclexplode(coalesce(n.nspacl,acldefault('n',n.nspowner))) a "
        "WHERE n.nspname='loom_stage' AND a.grantee<>n.nspowner",[]),
    {ok,_,[{ExtraTableGrants}]}=q(P,"SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace, "
        "LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a "
        "WHERE n.nspname='loom_stage' AND c.relkind='r' AND a.grantee<>c.relowner",[]),
    need(ExtraSchemaGrants=:=0 andalso ExtraTableGrants=:=0,insecure_staging_schema),
    {ok,Sql}=file:read_file(filename:join(filename:dirname(code:which(?MODULE)),"0001_staging.sql")),
    {ok,_,[{1,Hash,Catalog}]}=q(P,"SELECT version,checksum,catalog_checksum FROM loom_stage.version",[]),
    need(Hash=:=hash(Sql) andalso Catalog=:=catalog(P),incompatible_staging_schema).
catalog(P)->catalog(P,<<"loom_stage">>).
catalog(P,Schema)->
    Queries=[
        "SELECT c.relname,c.relkind::text,c.relpersistence::text,c.relrowsecurity,c.relforcerowsecurity "
        "FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname=$1",
        "SELECT c.relname,a.attname,a.attnum,format_type(a.atttypid,a.atttypmod),a.attnotnull,"
        "pg_get_expr(d.adbin,d.adrelid) FROM pg_attribute a JOIN pg_class c ON c.oid=a.attrelid "
        "JOIN pg_namespace n ON n.oid=c.relnamespace LEFT JOIN pg_attrdef d ON d.adrelid=a.attrelid AND d.adnum=a.attnum "
        "WHERE n.nspname=$1 AND a.attnum>0 AND NOT a.attisdropped",
        "SELECT c.relname,k.conname,pg_get_constraintdef(k.oid),k.convalidated FROM pg_constraint k "
        "JOIN pg_class c ON c.oid=k.conrelid JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname=$1",
        "SELECT c.relname,pg_get_indexdef(i.indexrelid),i.indisvalid,i.indisready FROM pg_index i "
        "JOIN pg_class c ON c.oid=i.indrelid JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname=$1"],
    hash(term_to_binary([begin {ok,_,Rs}=q(P,Q,[Schema]),lists:sort(Rs) end||Q<-Queries])).

manifest(B,H) when is_binary(B),byte_size(B)>0,byte_size(B)=<8388608 ->
    need(hash(B)=:=H,manifest_mismatch),
    %% Integrity/codec/row verification happens in legacy_bundle.py before the
    %% first write. This admin API additionally pins bounds and source identity.
    M=json:decode(B),
    need(maps:get(<<"format">>,M)=:= <<"loom-mnesia-export-v1">> andalso
        maps:get(<<"codec">>,M)=:= <<"loom-legacy-term-v1">> andalso
        maps:get(<<"source_schema">>,M)=:=9 andalso
        maps:get(<<"legacy_revision">>,M)=:= <<"adaa9f7c77dd732fc5bd2808b8b987811c61882c">>,unsupported_manifest),
    Is=instances(M),need(length(Is)>0 andalso length(Is)=<4096 andalso length(lists:usort(Is))=:=length(Is),invalid_instances),
    Cs=maps:get(<<"chunks">>,M),need(is_list(Cs) andalso length(Cs)=<100000,invalid_manifest),
    Total=lists:sum([begin
        N=maps:get(<<"rows">>,C),S=maps:get(<<"bytes">>,C),D=maps:get(<<"sha256">>,C),
        need(is_integer(N) andalso N>0 andalso N=<128 andalso is_integer(S) andalso S>0 andalso S=< ?MAX_CHUNK,invalid_manifest),
        digest(D),N
    end||C<-Cs]),
    need(Total=:=maps:get(<<"row_count">>,M),invalid_manifest),digest(maps:get(<<"source_sha256">>,M)),M;
manifest(_,_) -> fail(invalid_manifest).
instances(M)->lists:sort([begin I=base64:decode(maps:get(<<"id">>,V)),valid_id(I),I end||V<-maps:get(<<"instances">>,M)]).
valid_id(I)->need(is_binary(I) andalso byte_size(I)>0 andalso byte_size(I)=<256,invalid_id).
digest(D)->need(is_binary(D) andalso re:run(D,"^[0-9a-f]{64}$",[{capture,none}])=:=match,invalid_digest).

protect(F)->try {ok,F()} catch
    throw:{stage,R}->{error,R};
    _:_->{error,invalid_import_or_unavailable}
end.
tx(C,Mode,F)->
    case loom_pg_connection:open(C) of
        {ok,P}->
            Owner=self(),Token=make_ref(),
            Guard=spawn(fun()->Ref=monitor(process,Owner),receive
                {done,Token}->demonitor(Ref,[flush]);
                {'DOWN',Ref,process,Owner,_}->exit(P,kill)
                after 120000->exit(P,kill) end end),
            try
                Begin=case Mode of read->"BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY";write->"BEGIN" end,
                q(P,Begin,[]), Value=F(P),
                case loom_pg_connection:query(P,"COMMIT",[]) of
                    {ok,_,_}->Value;
                    _->fail(commit_unknown)
                end
            catch Class:Reason:Stack->
                _=loom_pg_connection:query(P,"ROLLBACK",[]),erlang:raise(Class,Reason,Stack)
            after Guard!{done,Token},epgsql:close(P) end;
        {error,R}->fail(R)
    end.
q(P,Sql,Args)->case loom_pg_connection:query(P,Sql,Args) of {error,R}->fail(R);R->R end.
need(true,_)->ok;need(false,R)->fail(R).
fail(R)->throw({stage,R}).
hash(B)->hex(crypto:hash(sha256,B)).
hex(B)->binary:encode_hex(B,lowercase).
