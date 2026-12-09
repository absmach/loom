%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Final offline migration boundary. All target writes freeze before verification.
-module(loom_pg_complete).
-export([install/1,run/6,status/3]).
-include_lib("kernel/include/file.hrl").
install(C)->loom_pg_stage:protect(fun()->
    {ok,#{schema_version:=9}}=loom_pg_migrations:check(C),
    loom_pg_stage:tx(C,write,fun(P)->
        q(P,"SELECT pg_advisory_xact_lock(74219931005)",[]),loom_pg_project:check(P),
        case q(P,"SELECT to_regclass('loom_stage.completion_version')::text",[]) of
            {ok,_,[{null}]}->
                Results=epgsql:squery(P,sql()),
                need(is_list(Results) andalso lists:all(fun({ok,_,_})->true;(_)->false end,Results),install_failed),
                {ok,1}=q(P,"INSERT INTO loom_stage.completion_version VALUES(1,$1,$2)",[hash(sql()),loom_pg_stage:catalog(P,<<"public">>)]),
                {ok,1}=q(P,"UPDATE loom_stage.version SET catalog_checksum=$1",[loom_pg_stage:catalog(P)]);
            _->ok
        end,
        %% Tighten targets provisioned before the restricted runtime grants.
        q(P,"REVOKE INSERT,UPDATE,DELETE ON loom.import_receipts,loom.import_chunks FROM loom_runtime",[]),
        q(P,"REVOKE UPDATE,DELETE ON loom.instances FROM loom_runtime",[]),
        q(P,"GRANT UPDATE(owner_epoch,owner_backend_pid) ON loom.instances TO loom_runtime",[]),
        check(P),#{completion_version=>1,activation_ready=>false}
    end)
end).
status(C,Id,H)->loom_pg_stage:protect(fun()->
    loom_pg_archive:load_atoms(),
    loom_pg_stage:tx(C,read,fun(P)->
        check(P),{ok,_,[{Id,H}]}=q(P,"SELECT migration_id,manifest_sha256 FROM loom_stage.bundle",[]),
        case q(P,"SELECT manifest_sha256,receipt FROM loom_stage.completion",[]) of
            {ok,_,[{H,B}]}->decode(B);
            {ok,_,[]}->#{state=><<"importing">>,activation_ready=>false}
        end
    end)
end).
run(C,Mode,Id,Hash,AuthorityPath,AuthorityHash)->loom_pg_stage:protect(fun()->
    loom_pg_archive:load_atoms(),A=authority(AuthorityPath,AuthorityHash,Hash),
    {ok,#{schema_version:=9}}=loom_pg_migrations:check(C),
    TxMode=case Mode of verify_final->read;_->write end,
    loom_pg_stage:tx(C,TxMode,fun(P)->
        case TxMode of write->freeze(P);read->ok end,
        check(P),
        {ok,_,[{Id,B,Hash}]}=q(P,"SELECT migration_id,manifest,manifest_sha256 FROM loom_stage.bundle",[]),
        need(hash(B)=:=Hash,manifest_mismatch),M=json:decode(B),loom_pg_host:inventory(M),
        Existing=q(P,"SELECT manifest_sha256,authority_sha256,receipt FROM loom_stage.completion",[]),
        case {Mode,Existing} of
            {activate,{ok,_,[{Hash,AuthorityHash,Receipt}]}}->
                %% Resolve unknown COMMIT through the durable binding, even after
                %% normal runtime recovery has legitimately changed native rows.
                decode(Receipt);
            {activate,{ok,_,[_]}}->throw({stage,host_authority_mismatch});
            _->perform(P,Mode,Id,Hash,M,A,AuthorityHash)
        end
    end)
end).
perform(P,Mode,Id,Hash,M,A,AH)->
    case Mode of
        abort->ready_guard(P,Id,M);
        _->loom_pg_stage:guard(P,Id,M),
            Expected=enc(#{migration_id=>Id,manifest_sha256=>Hash}),
            {ok,_,InstancePayloads}=q(P,"SELECT payload FROM loom.instances",[]),
            {ok,_,ImportPayloads}=q(P,"SELECT payload FROM loom.import_receipts",[]),
            need(lists:all(fun({V})->V=:=Expected end,InstancePayloads++ImportPayloads),target_changed)
    end,
    %% A fixed final-verification envelope fails closed instead of truncating.
    need(maps:get(<<"row_count">>,M)=<10000 andalso
        lists:sum([maps:get(<<"bytes">>,D)||D<-maps:get(<<"chunks">>,M)])=<67108864,verification_limit),
    archive_inventory(P,M),
    {ok,_,[{0}]}=q(P,"SELECT count(*) FROM loom.import_chunks",[]),
    {Source,Hosts}=source(P,M),
    case Mode of
        host->
            %% Host rows and the completion receipts commit together. Repeating
            %% this bounded phase compares identical rows; it never overwrites.
            Count=loom_pg_host:project(P,Hosts,false),loom_pg_host:key(P,maps:get(key,A)),
            lists:foreach(fun({N,D})->
                {ok,_}=q(P,"INSERT INTO loom_stage.host_chunks VALUES($1,$2,$3) ON CONFLICT DO NOTHING",
                    [N,maps:get(<<"sha256">>,D),host_count(P,N,M)])
            end,numbered(M)),
            loom_pg_host:verify(P,Hosts,maps:get(key,A)),host_receipts(P,M),
            #{state=><<"importing">>,host_rows=>Count,activation_ready=>false};
        _->
            lists:foreach(fun({N,_})->loom_pg_verify:within(P,Id,Hash,N,Mode=/=abort) end,numbered(M)),
            host_receipts(P,M),loom_pg_host:verify(P,Hosts,maps:get(key,A)),
            loom_pg_host:authority(Source,Hosts,A),
            Target=[{I,T,loom_pg_read:get(P,I,T,element(2,R))}||{I,T,R}<-Source],
            Views=loom_pg_views:compare(Source,Target,instances(M),A),
            Base=Views#{manifest_sha256=>Hash,authority_sha256=>AH,engine_preflight=><<"passed">>,
                host_authority=><<"passed">>,host_migration=><<"passed">>,public_view_comparison=><<"passed">>,
                source_rows=>maps:get(<<"row_count">>,M),instances=>length(instances(M)),
                state=><<"importing">>,activation_ready=>true},
            %% Expiry is checked again after potentially expensive verification.
            need(erlang:system_time(millisecond)<maps:get(expires,A),host_authority_expired),
            case Mode of
                verify_final->Base;
                activate->activate(P,Id,Hash,AH,Base,M,A);
                abort->
                    {ok,_}=q(P,"UPDATE loom.instances SET activation='importing'",[]),
                    Payload=enc(#{migration_id=>Id,manifest_sha256=>Hash}),
                    {ok,_}=q(P,"UPDATE loom.import_receipts SET state='importing',payload=$1",[Payload]),
                    {ok,1}=q(P,"DELETE FROM loom_stage.completion",[]),
                    {ok,_,_}=q(P,"REVOKE ALL ON public.dashboard_host_drafts,public.dashboard_host_submissions,public.dashboard_host_migration_settings FROM loom_runtime",[]),
                    Base#{state:= <<"importing">>,activation_ready:=false,aborted=>true}
            end
    end.
activate(P,Id,H,AH,Base,M,A)->
    need(maps:get(writers_stopped,A) andalso maps:get(admission_closed,A),cutover_not_quiescent),
    Receipt=Base#{state:= <<"activated">>,activation_ready:=false,execution_started=>false},
    {ok,1}=q(P,"INSERT INTO loom_stage.completion(manifest_sha256,authority_sha256,receipt) VALUES($1,$2,$3)",[H,AH,enc(Receipt)]),
    N=length(instances(M)),
    {ok,N}=q(P,"UPDATE loom.import_receipts SET state='activated',payload=$1 WHERE migration_id=$2 AND state='importing'",[enc(Receipt),Id]),
    {ok,N}=q(P,"UPDATE loom.instances SET activation='ready' WHERE activation='importing' AND owner_epoch=0 AND owner_backend_pid IS NULL",[]),
    %% The runtime retains its existing core grants. Host grants are explicit and
    %% limited; migration metadata and retained authority settings stay private.
    {ok,_,_}=q(P,"GRANT SELECT,INSERT,UPDATE,DELETE ON public.dashboard_host_drafts,public.dashboard_host_submissions TO loom_runtime",[]),
    {ok,_,_}=q(P,"GRANT SELECT ON public.dashboard_host_migration_settings TO loom_runtime",[]),
    Receipt.
ready_guard(P,Id,M)->
    {ok,_,Is}=q(P,"SELECT instance_id,activation,owner_epoch,owner_backend_pid FROM loom.instances ORDER BY instance_id",[]),
    need(Is=:=[{I,<<"ready">>,0,null}||I<-instances(M)],rollback_boundary_crossed),
    {ok,_,Rs}=q(P,"SELECT instance_id,migration_id,source_digest,state FROM loom.import_receipts ORDER BY instance_id",[]),
    need(Rs=:=[{I,Id,maps:get(<<"source_sha256">>,M),<<"activated">>}||I<-instances(M)],rollback_boundary_crossed).
archive_inventory(P,M)->
    {ok,_,Chunks}=q(P,"SELECT chunk_number,digest,row_count,byte_count FROM loom_stage.chunks ORDER BY chunk_number",[]),
    Expected=[{N,maps:get(<<"sha256">>,D),maps:get(<<"rows">>,D),maps:get(<<"bytes">>,D)}||{N,D}<-numbered(M)],
    need(Chunks=:=Expected,corrupt_staging),
    {ok,_,[{C,R,B}]}=q(P,"SELECT staged_chunks,staged_rows,staged_bytes FROM loom_stage.bundle",[]),
    need(C=:=length(Expected) andalso R=:=maps:get(<<"row_count">>,M) andalso
        B=:=lists:sum([Bytes||{_,_,_,Bytes}<-Expected]),corrupt_staging).
source(P,M)->
    lists:foldl(fun({N,D},{Core,Hosts})->
        loom_pg_stage:verify_chunk(P,N,maps:get(<<"sha256">>,D),maps:get(<<"rows">>,D),maps:get(<<"bytes">>,D)),
        {ok,_,Rows}=q(P,"SELECT payload FROM loom_stage.rows WHERE chunk_number=$1 ORDER BY row_number",[N]),
        lists:foldl(fun({Raw},{Cs,Hs})->case loom_pg_archive:envelope(Raw) of
            {<<"loom_scoped_records">>,[K,_,V]}->{I,T,_}=loom_pg_archive:decode(K),{[{I,T,loom_pg_archive:decode(V)}|Cs],Hs};
            {Name,Fields}->case maps:is_key(Name,maps:get(<<"host_migrations">>,M)) of
                true->{Cs,[{Name,[loom_pg_archive:decode(F)||F<-Fields]}|Hs]};false->{Cs,Hs} end
        end end,{Core,Hosts},Rows)
    end,{[],[]},numbered(M)).
host_count(P,N,M)->
    {ok,_,Rows}=q(P,"SELECT payload FROM loom_stage.rows WHERE chunk_number=$1",[N]),
    length([ok||{B}<-Rows,{Name,_}<-[loom_pg_archive:envelope(B)],maps:is_key(Name,maps:get(<<"host_migrations">>,M))]).
host_receipts(P,M)->
    {ok,_,Actual}=q(P,"SELECT chunk_number,digest,row_count FROM loom_stage.host_chunks ORDER BY chunk_number",[]),
    need(Actual=:=[{N,maps:get(<<"sha256">>,D),host_count(P,N,M)}||{N,D}<-numbered(M)],incomplete_host_migration).
freeze(P)->
    q(P,"SELECT pg_advisory_xact_lock(74219931005)",[]),
    {ok,_,Tables}=q(P,"SELECT schemaname,tablename FROM pg_tables WHERE schemaname IN ('loom','loom_stage','public') ORDER BY schemaname,tablename",[]),
    lists:foreach(fun({S,T})->need(re:run(T,"^[a-z_]+$",[{capture,none}])=:=match,incompatible_completion_schema),
        q(P,["LOCK TABLE ",S,".",T," IN SHARE ROW EXCLUSIVE MODE"],[]) end,Tables).
check(P)->
    loom_pg_project:check(P),{ok,_,[{1,H,Catalog}]}=q(P,"SELECT version,checksum,catalog_checksum FROM loom_stage.completion_version",[]),
    need(H=:=hash(sql()) andalso Catalog=:=loom_pg_stage:catalog(P,<<"public">>),incompatible_completion_schema),
    {ok,_,Tables}=q(P,"SELECT tablename FROM pg_tables WHERE schemaname='public' ORDER BY tablename",[]),
    need(Tables=:=[{<<"dashboard_host_drafts">>},{<<"dashboard_host_migration_settings">>},{<<"dashboard_host_submissions">>}],unresolved_host_state).
authority(Path,Hash,Manifest)->
    B=read(Path,1048576),need(hash(B)=:=Hash,host_authority_mismatch),A=json:decode(B),
    need(maps:get(<<"format">>,A)=:= <<"dashboard-pg5-authority-v1">> andalso
        maps:get(<<"manifest_sha256">>,A)=:=Manifest andalso maps:get(<<"external_state">>,A)=:=[],unresolved_host_state),
    Root=filename:dirname(filename:dirname(filename:dirname(code:which(?MODULE)))),
    PolicyFiles=["policy.ex","operation.ex","remote_operation.ex","repair_operation.ex","artifacts.ex"],
    Policy=hash([read(filename:join([Root,"examples/dashboard_host/lib/dashboard_host",F]),1048576)||F<-PolicyFiles]),
    need(maps:get(<<"policy_sha256">>,A)=:=Policy,host_policy_mismatch),
    Key=read(binary_to_list(maps:get(<<"receipt_key_file">>,A)),64),
    need(byte_size(Key)=:=32 andalso hash(Key)=:=maps:get(<<"receipt_key_sha256">>,A),host_authority_mismatch),
    Exp=maps:get(<<"expires_at_unix_ms">>,A),need(is_integer(Exp) andalso erlang:system_time(millisecond)<Exp,host_authority_expired),
    Cs=[context(C)||C<-maps:get(<<"contexts">>,A)],need(length(Cs)>0 andalso length(Cs)=<4096,host_authority_denied),
    #{key=>Key,contexts=>Cs,expires=>Exp,writers_stopped=>maps:get(<<"source_writers_stopped">>,A),
      admission_closed=>maps:get(<<"target_admission_closed">>,A)}.
context(C)->
    Scope=maps:get(<<"scope">>,C),Actor=maps:get(<<"actor">>,C),
    need(maps:get(<<"schema_version">>,C)=:=1 andalso map_size(C)=:=3 andalso
        map_size(Scope)=:=3 andalso map_size(Actor)=:=2,host_authority_denied),
    R=#{schema_version=>1,scope=>maps:from_list([{K,maps:get(atom_to_binary(K),Scope)}||K<-[application,tenant,resource]]),
        actor=>maps:from_list([{K,maps:get(atom_to_binary(K),Actor)}||K<-[id,authority_ref]])},
    {ok,_}=loom_protocol:validate(context,R),R.
read(P,Max)->{ok,#file_info{type=regular,size=N}}=file:read_link_info(P),need(N=<Max,verification_limit),
    {ok,B}=file:read_file(P),need(byte_size(B)=<Max,verification_limit),B.
numbered(M)->Ds=maps:get(<<"chunks">>,M),lists:zip(lists:seq(0,length(Ds)-1),Ds).
instances(M)->lists:sort([base64:decode(maps:get(<<"id">>,V))||V<-maps:get(<<"instances">>,M)]).
sql()->read(filename:join(filename:dirname(code:which(?MODULE)),"0003_completion.sql"),1048576).
enc(V)->{ok,B}=loom_pg_codec:encode(V),B.
decode(B)->{ok,V}=loom_pg_codec:decode(B),V.
hash(B)->loom_pg_stage:hash(B).
q(P,S,A)->loom_pg_stage:q(P,S,A).
need(B,R)->loom_pg_stage:need(B,R).
