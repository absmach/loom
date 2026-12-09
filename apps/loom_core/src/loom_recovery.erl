%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Controlled restore across independent stores. Evidence is host-verified.
-module(loom_recovery).
-include_lib("loom_store/include/loom_store.hrl").
-export([boot/2,check/2,admit/2,status/1,run/4,call/3,scope_status/2,check_scope/3]).

boot(_S,undefined)->#{};
boot({loom_store_pg,#{pool:=#{config:=EngineConfig}}}=S,#{module:=M,options:=Opts}=Config)->
    {module,M}=code:ensure_loaded(M),
    case lists:all(fun({F,A})->erlang:function_exported(M,F,A) end,
            [{status,2},{admit,6},{scope_status,3},{retire,4},{forget,4},{begin_recovery,4},{reopen,4},{verify,4},{verify_workflow,5}]) of
        true->ok;false->error({loom_lifecycle,incompatible_recovery_adapter})
    end,
    case maps:get(pool,Opts,undefined) of
        #{config:=#{database:=Database}} when Database=:=map_get(database,EngineConfig)->
            error({loom_lifecycle,independent_recovery_database_required});
        _->ok
    end,
    Local=loom_store_lifecycle:get(S,#{},recovery,<<"epoch">>),
    Epoch=case Local of
        #{epoch:=N}->N;
        none->
            {loom_store_pg,#{instance:=Id}}=S,
            case {M:status(Id,Opts),loom_store:bounded_list(S,projects,0)} of
                {{ok,#{epoch:=1,state:=open}},{ok,[]}}->
                    loom_store_lifecycle:put(S,#{},recovery,<<"epoch">>,#{epoch=>1}),1;
                _->0
            end
    end,
    #{recovery=>Config,recovery_epoch=>Epoch}.

check(O,Action)->
    Protected=[submit,execute,submit_operation,worker_claim,worker_start,worker_heartbeat,
        reserve_usage,lease_prepare,lease_activate,runtime_prepare,runtime_bound,runtime_status,
        run_schedule,trigger_schedule,resume,retry,schedule_retry],
    case maps:is_key(recovery,O) andalso lists:member(Action,Protected) of
        false->ok;
        true->case status(O) of
            {ok,#{state:=open,epoch:=Epoch}}->
                case Epoch=:=maps:get(recovery_epoch,O) of true->ok;false->err(recovery_required) end;
            _->err(recovery_required)
        end
    end.
status(#{recovery:=#{module:=M,options:=Opts},instance_id:=Id})->
    try M:status(Id,Opts) catch _:_->{error,recovery_authority_unavailable} end;
status(_)->{ok,#{state=>unconfigured,epoch=>0}}.
admit(#{recovery:=#{module:=M,options:=Opts},instance_id:=Id,recovery_epoch:=Epoch},P)->
    try M:admit(Id,P#project.id,maps:get(digest,loom_workflow:metadata(P)),Epoch,maps:get(scope,maps:get(context,loom_workflow:metadata(P))),Opts) of
        {ok,new}->ok;
        {error,Code}->err(Code);
        _->err(recovery_required)
    catch _:_ ->err(recovery_required) end;
admit(_,_) ->ok.

run(restore_status,O,_,_)->
    case status(O) of
        {ok,D}->{ok,D#{schema_version=>1,local_epoch=>maps:get(recovery_epoch,O,0)}};
        _->err(recovery_required)
    end;
run(_,O,_,_) when not is_map_key(recovery,O)->err(recovery_not_configured);
run(restore_begin,O,C,Cmd)->
    Identity=loom_lifecycle:digest({maps:get(scope,C),maps:get(actor,C),maps:get(command_id,Cmd)}),
    call(O,begin_recovery,[Identity,maps:get(expected_epoch,Cmd)]);
run(restore_reconcile,O,C,Cmd)->
    Epoch=maps:get(expected_epoch,Cmd),Ref=maps:get(receipt_ref,Cmd),
    case status(O) of
        {ok,#{epoch:=Epoch,state:=closed}} ->
            case call(O,verify,[Epoch,Ref]) of
                {ok,Proof}->case valid_proof(Proof,Ref) of
                    true->reconcile(O,C,Cmd,Proof);
                    false->err(invalid_recovery_evidence)
                end;
                _->err(invalid_recovery_evidence)
            end;
        _->err(recovery_required)
    end;
run(restore_open,O,_,Cmd)->
    S=loom_services:store(O),Epoch=maps:get(expected_epoch,Cmd),Ref=maps:get(receipt_ref,Cmd),
    Local=loom_store_lifecycle:get(S,#{},recovery,<<"epoch">>),
    case Local of
        #{epoch:=Epoch,receipt_ref:=Ref} ->
            case maps:get(recovery_epoch,O)=:=Epoch andalso loom_store_lifecycle:recovery_ready(S) of
                true->call(O,reopen,[Epoch,Ref]);
                false->err(recovery_restart_required)
            end;
        _->err(recovery_required)
    end.

reconcile(O,C,Cmd,Proof)->
    S=loom_services:store(O),Epoch=maps:get(expected_epoch,Cmd),Ref=maps:get(receipt_ref,Cmd),
    loom_store:authorized_transaction(S,
        fun()->loom_store_lifecycle:recovery_ready(S) end,
        fun(_)->loom_authorization:check(O,lifecycle_recovery,C,#{command=>Cmd,evidence=>Proof}) end,
        fun(Ready)->
            case Ready of
                false->err(recovery_unresolved);
                true->
                    lists:foreach(fun(#{scope:=Sc,resource_id:=Id,fence:=Floor})->
                        Key={Sc,Id},Old=case loom_store:get(S,resource_leases,Key) of
                            {ok,#resource_lease{data=D}}->maps:get(fence,D);_->0 end,
                        loom_store:put(S,resource_leases,#resource_lease{id=Key,data=#{state=>released,
                            fence=>max(Floor,Old),release_receipt=>Ref}})
                    end,maps:get(lease_floors,Proof)),
                    loom_store_lifecycle:counter_floor(S,maps:get(counter_floor,Proof)),
                    lists:foreach(fun(Row)->restore_call(S,Row) end,maps:get(usage_rows,Proof)),
                    Totals=loom_store:budget_totals(S,<<>>),
                    case not maps:get(unknown,Totals) andalso maps:get(global,Totals)>=maps:get(minimum_microunits,Proof) of
                        true->ok;false->error({loom_lifecycle,recovery_unresolved}) end,
                    loom_store_lifecycle:put(S,#{},recovery,<<"epoch">>,#{epoch=>Epoch,receipt_ref=>Ref,
                        evidence_digest=>loom_lifecycle:digest(Proof)}),
                    {ok,#{schema_version=>1,epoch=>Epoch,state=>reconciled,restart_required=>true}}
            end
        end).
call(#{recovery:=#{module:=M,options:=Opts},instance_id:=Id},F,Args)->
    try apply(M,F,[Id|Args]++[Opts]) of
        {ok,D}->{ok,D};
        {error,Code} when is_atom(Code)->err(Code);
        _->err(recovery_required)
    catch _:_ ->err(recovery_required) end.
valid_proof(#{receipt_ref:=Ref,external_writers_fenced:=true,sessions_stopped:=true,
        missing_interval_reconciled:=true,counter_floor:=Counter,minimum_microunits:=Cost,lease_floors:=Leases,usage_rows:=Usage},Ref)->
    valid_usage(Usage) andalso integer(Counter) andalso integer(Cost) andalso is_list(Leases) andalso length(Leases)=<64 andalso
    lists:all(fun(#{scope:=Sc,resource_id:=Id,fence:=Fence})->
        loom_lifecycle:id(Id) andalso is_map(Sc) andalso maps:size(Sc)=:=3 andalso
        lists:sort(maps:keys(Sc))=:=lists:sort([application,tenant,resource]) andalso
        lists:all(fun loom_lifecycle:id/1,maps:values(Sc)) andalso integer(Fence) andalso Fence>0;
        (_)->false end,Leases);
valid_proof(_,_) ->false.
valid_usage(Rows) when is_list(Rows),length(Rows)=<128 ->
    lists:all(fun(#{scope:=Sc,source:=Source,unit_version:=Unit}=R)->
        valid_scope(Sc) andalso loom_lifecycle:id(Source) andalso loom_lifecycle:id(Unit) andalso
        loom_history_import:valid_rows([maps:without([scope,source,unit_version],R)]) andalso
        is_integer(maps:get(microunits,R)) andalso is_integer(maps:get(tokens,R));(_)->false end,Rows);
valid_usage(_)->false.
valid_scope(Sc) when is_map(Sc)->lists:sort(maps:keys(Sc))=:=lists:sort([application,tenant,resource]) andalso
    lists:all(fun loom_lifecycle:id/1,maps:values(Sc));
valid_scope(_)->false.
restore_call(S,#{scope:=Sc,call_id:=Id}=Row)->
    Original=maps:remove(scope,Row),
    case {loom_store:get(S,usage_calls,{Sc,Id}),loom_store_lifecycle:get(S,Sc,history,Id)} of
        {{ok,#usage_call{data=#{settlement:=#{microunits:=Cost,tokens:=Tokens}}}},none}
                when Cost=:=map_get(microunits,Row),Tokens=:=map_get(tokens,Row)->ok;
        {{error,not_found},#{original:=Original}}->ok;
        {{error,not_found},none}->
            Counts=loom_store_lifecycle:account_counts(S,Sc),Policy=loom_lifecycle:policy(S,Sc),
            case maps:get(history_rows,Counts)<maps:get(max_history_rows,Policy) of
                true->loom_store_lifecycle:put(S,Sc,history,Id,Original#{original=>Original,
                    activated=>true,revision=>0,corrections=>[]});
                false->error({loom_lifecycle,quota_exceeded}) end;
        _->error({loom_lifecycle,import_conflict})
    end.
integer(N)->is_integer(N) andalso N>=0 andalso N=<9007199254740991.
err(C)->loom_workflow:error_result(C).

scope_status(#{recovery:=_}=O,Scope)->call(O,scope_status,[Scope]);
scope_status(_,_) -> {ok,#{state=>open}}.

check_scope(O,Action,#{scope:=Scope})->
    case lists:member(Action,[submit,execute,submit_operation,worker_claim,worker_start,worker_heartbeat,
            reserve_usage,lease_prepare,lease_activate,runtime_prepare,runtime_bound,run_schedule,
            trigger_schedule,resume,retry,schedule_retry,create_schedule]) of
        false->ok;
        true->case scope_status(O,Scope) of {ok,#{state:=open}}->ok;{ok,#{state:=retired}}->err(namespace_retired);_->err(recovery_required) end
    end.
