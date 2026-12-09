%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Independent host recovery authority. Never restore this database with Loom.
-module(loom_recovery_pg).
-export([initialize/3,status/2,begin_recovery/4,admit/5,admit/6,reopen/4,verify/4,scope_status/3,retire/4,forget/4,verify_workflow/5]).

initialize(Id,Limit,#{pool:=Pool}) when is_integer(Limit),Limit>0,Limit=<1000000 ->
    loom_pg_host_tx:run(Pool,fun(T)->
        q(T,"INSERT INTO loom.recovery_authorities(namespace,epoch,state,capacity) VALUES($1,1,'open',$2) ON CONFLICT DO NOTHING",[Id,Limit]),
        {ok,_,[{_,_,Limit}]}=q(T,"SELECT epoch,state,capacity FROM loom.recovery_authorities WHERE namespace=$1 FOR UPDATE",[Id]),
        read(T,Id)
    end).
status(Id,#{pool:=Pool})->loom_pg_host_tx:run(Pool,fun(T)->read(T,Id) end).
read(T,Id)->
    case q(T,"SELECT epoch,state FROM loom.recovery_authorities WHERE namespace=$1 FOR SHARE",[Id]) of
        {ok,_,[{Epoch,State}]}->#{epoch=>Epoch,state=>binary_to_existing_atom(State)};
        _->loom_pg_host_tx:abort(recovery_authority_missing)
    end.
begin_recovery(Id,Command,Expected,#{pool:=Pool}) ->
    loom_pg_host_tx:run(Pool,fun(T)->
        lock(T,Id),
        Hash=loom_lifecycle:digest({begin_recovery,Expected}),
        case receipt(T,Id,Command,Hash) of
            none->
                #{epoch:=Epoch}=read(T,Id),
                case Epoch=:=Expected andalso Epoch<9007199254740991 of
                    true->ok;false->loom_pg_host_tx:abort(stale_revision)
                end,
                q(T,"UPDATE loom.recovery_authorities SET epoch=epoch+1,state='closed' WHERE namespace=$1",[Id]),
                Reply=read(T,Id),save(T,Id,Command,Hash,Reply),Reply;
            Reply->Reply
        end
    end).
admit(Id,Workflow,Digest,Epoch,Opts) -> admit(Id,Workflow,Digest,Epoch,#{},Opts).
admit(Id,Workflow,Digest,Epoch,Scope,#{pool:=Pool}) ->
    loom_pg_host_tx:run(Pool,fun(T)->
        lock(T,Id),require(T,Id,Epoch,open),
        case retired(T,Id,Scope) of none->ok;_->loom_pg_host_tx:abort(namespace_retired) end,
        case q(T,"SELECT digest FROM loom.recovery_submissions WHERE namespace=$1 AND workflow_id=$2",[Id,Workflow]) of
            {ok,_,[]}->
                {ok,_,[{N,Limit}]}=q(T,"SELECT (SELECT count(*) FROM loom.recovery_submissions WHERE namespace=$1),capacity FROM loom.recovery_authorities WHERE namespace=$1",[Id]),
                case N<Limit of true->ok;false->loom_pg_host_tx:abort(quota_exceeded) end,
                q(T,"INSERT INTO loom.recovery_submissions(namespace,workflow_id,digest,epoch) VALUES($1,$2,$3,$4)",[Id,Workflow,Digest,Epoch]),new;
            {ok,_,[{Digest}]}->loom_pg_host_tx:abort(recovery_required);
            _->loom_pg_host_tx:abort(idempotency_conflict)
        end
    end).
reopen(Id,Epoch,Receipt,#{pool:=Pool})->
    loom_pg_host_tx:run(Pool,fun(T)->
        lock(T,Id),Hash=loom_lifecycle:digest({reopen,Epoch,Receipt}),
        Command= <<"open-",(integer_to_binary(Epoch))/binary>>,
        case receipt(T,Id,Command,Hash) of
            none->require(T,Id,Epoch,closed),
                q(T,"UPDATE loom.recovery_authorities SET state='open' WHERE namespace=$1 AND epoch=$2",[Id,Epoch]),
                Reply=read(T,Id),save(T,Id,Command,Hash,Reply),Reply;
            Reply->Reply
        end
    end).
verify(Id,Epoch,Ref,#{verifier:=M,verifier_options:=O})->M:verify_recovery(Id,Epoch,Ref,O);
verify(_,_,_,_)->{error,recovery_evidence_required}.
lock(T,Id)->
    case q(T,"SELECT epoch FROM loom.recovery_authorities WHERE namespace=$1 FOR UPDATE",[Id]) of
        {ok,_,[_]}->ok;_->loom_pg_host_tx:abort(recovery_authority_missing)
    end.
require(T,Id,Epoch,State)->case read(T,Id) of
    #{epoch:=Epoch,state:=State}->ok;_->loom_pg_host_tx:abort(recovery_required) end.
receipt(T,Id,Command,Hash)->
    case q(T,"SELECT digest,payload FROM loom.recovery_commands WHERE namespace=$1 AND command_id=$2",[Id,Command]) of
        {ok,_,[]}->none;
        {ok,_,[{Hash,B}]}->loom_pg_records:decode(B);
        _->loom_pg_host_tx:abort(idempotency_conflict)
    end.
save(T,Id,Command,Hash,Reply)->
    q(T,"INSERT INTO loom.recovery_commands(namespace,command_id,digest,payload) VALUES($1,$2,$3,$4)",[Id,Command,Hash,loom_pg_records:encode(Reply)]).
q(T,Sql,Args)->loom_pg_host_tx:query(T,Sql,Args).

scope_status(Id,Scope,#{pool:=Pool})->loom_pg_host_tx:run(Pool,fun(T)->
    case retired(T,Id,Scope) of none->#{state=>open};D->D end end).
retired(T,Id,Scope)->
    case q(T,"SELECT receipt FROM loom.recovery_retired_scopes WHERE namespace=$1 AND scope=$2",[Id,loom_pg_records:encode(Scope)]) of
        {ok,_,[]}->none;{ok,_,[{B}]}->loom_pg_records:decode(B) end.
retire(Id,Scope,Command,#{pool:=Pool})->loom_pg_host_tx:run(Pool,fun(T)->
    lock(T,Id),
    case retired(T,Id,Scope) of
        none->Reply=#{state=>retired,command_id=>Command},
            q(T,"INSERT INTO loom.recovery_retired_scopes(namespace,scope,command_id,receipt) VALUES($1,$2,$3,$4)",
                [Id,loom_pg_records:encode(Scope),Command,loom_pg_records:encode(Reply)]),Reply;
        Reply->Reply
    end end).
forget(Id,Scope,Ids,#{pool:=Pool}) when length(Ids)=<8 ->loom_pg_host_tx:run(Pool,fun(T)->
    lock(T,Id),case retired(T,Id,Scope) of none->loom_pg_host_tx:abort(namespace_open);_->ok end,
    q(T,"DELETE FROM loom.recovery_submissions WHERE namespace=$1 AND workflow_id=ANY($2::bytea[])",[Id,Ids]),#{forgotten=>length(Ids)} end).
verify_workflow(Id,Epoch,Workflow,Ref,#{verifier:=M,verifier_options:=O})->
    M:verify_workflow_recovery(Id,Epoch,Workflow,Ref,O).
