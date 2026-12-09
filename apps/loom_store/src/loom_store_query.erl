%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Private read-only records for collection projections. These must never be used
%% for commands, detailed snapshots or dispatch. Keep original records untouched.
-module(loom_store_query).
-include("loom_store.hrl").
-export([compact/1,encode/1,decode/1]).

compact(P=#project{planning_context=#{workflow:=W}}) ->
    Base=maps:with([instance_id,revision,created_at,finished_at,updated_at,deadline,statuses,task_ids|links()],W),
    Held=case maps:find(hold,W) of {ok,H}->Base#{hold=>maps:with([status],H)}; error->Base end,
    Definition=maps:get(definition,W,#{}),
    Steps=[maps:with([id,kind,operation,operation_version],S)||S<-maps:get(steps,Definition,[])],
    Small=Held#{context=>maps:with([scope],maps:get(context,W,#{})),
        submission=>maps:with([host_run_id,session,tags,ttl_ms,idempotency_window_ms],maps:get(submission,W,#{})),
        definition=>(maps:with([name,definition_version,policy_version],Definition))#{steps=>Steps}},
    P#project{requested_by=undefined,planning_context=#{workflow=>Small}};
compact(E=#execution{result=R}) ->
    Small=maps:with([budget,capacity,budget_usage,call_liability,call_usage_overflow],R),
    WithIntent=case maps:is_key(intent,R) of true->Small#{intent=>true};false->Small end,
    WithCorrections=case maps:find(budget_corrections,R) of
        {ok,Cs}->WithIntent#{budget_corrections=>[maps:with([usage_microunits],C)||C<-Cs]};
        error->WithIntent
    end,
    E#execution{output= <<>>,result=WithCorrections};
compact(Record) -> Record.

%% Positional JSON avoids repeatedly decoding and canonicalizing the full native
%% tagged-map envelope during cohort reads. Only these fixed query fields enter
%% this format; binary identifiers remain lossless base64 and atoms never intern.
encode(Record) -> encode(Record,2).

%% Summaries carrying a session, tags, a hold, a worker build or a link to another
%% run use the existing native compact format. Positional p1/p2 rows remain
%% byte-compatible; legacy rows have no inferred correlation.
encode(P=#project{planning_context=#{workflow:=W}},Version) ->
    case extended(W) of
        true -> loom_pg_records:encode(compact(P));
        false -> positional(P,W,Version)
    end;
encode(P=#project{},_) -> loom_pg_records:encode(P);
encode(E=#execution{result=R},_) when is_map_key(call_liability,R); is_map_key(call_usage_overflow,R) ->
    loom_pg_records:encode(compact(E));
encode(E=#execution{result=R},Version) ->
    B=fun(V)->b(V,Version) end, OptionalB=fun(V)->optional_b(V,Version) end,
    Value=[tag(execution,Version),B(E#execution.id),OptionalB(E#execution.project_id),OptionalB(E#execution.task_id),
        E#execution.attempt,atom_to_binary(E#execution.status),
        field(R,budget,[reason,reserved_microunits,limit_microunits,workflow_limit_microunits]),
        field(R,capacity,[reserved,reason,limit]),maps:is_key(intent,R),
        case maps:find(budget_usage,R) of error->[];{ok,U}->[U] end,
        case maps:find(budget_corrections,R) of error->[];{ok,Cs}->[[maps:get(usage_microunits,C)||C<-Cs]] end],
    iolist_to_binary(json:encode(Value)).


%% Run links and summary fields that postdate the positional format.
links() -> [worker_build,continued_from,handles_failure_of,compensates,compensation,
    replayed_from,rewound_from,schedule,called_by,pause,started_by,start_at_unix_ms].
extended(W) ->
    lists:any(fun(K)->is_map_key(K,W) end,[hold|links()]) orelse
        lists:any(fun(K)->is_map_key(K,maps:get(submission,W,#{})) end,[session,tags,ttl_ms,idempotency_window_ms]).

positional(P,W,Version) ->
    B=fun(V)->b(V,Version) end, OptionalB=fun(V)->optional_b(V,Version) end,
    case W of
        #{instance_id:=I,context:=#{scope:=#{application:=A,tenant:=T,resource:=R}},
          submission:=#{host_run_id:=Host},definition:=#{name:=Name,definition_version:=DV,policy_version:=PV,steps:=Steps},
          revision:=Rev,created_at:=Created,deadline:=Deadline,task_ids:=Ids,statuses:=Statuses} ->
            Value=[tag(project,Version),B(P#project.id),atom_to_binary(P#project.status),B(I),[B(A),B(T),B(R)],
                B(Host),B(Name),B(DV),B(PV),Rev,Created,Deadline,maps:get(updated_at,W,Created),maps:get(finished_at,W,null),
                [[B(maps:get(id,S)),atom_to_binary(maps:get(kind,S)),OptionalB(maps:get(operation,S,undefined)),
                    OptionalB(maps:get(operation_version,S,undefined))]||S<-Steps],
                [[B(K),B(V)]||{K,V}<-lists:sort(maps:to_list(Ids))],
                [[B(K),atom_to_binary(V)]||{K,V}<-lists:sort(maps:to_list(Statuses))]],
            iolist_to_binary(json:encode(Value));
        _ -> loom_pg_records:encode(compact(P))
    end.

field(R,Key,Keys) -> case maps:find(Key,R) of
    error -> [];
    {ok,M} -> [[[atom_to_binary(K),scalar(V)]||{K,V}<-lists:sort(maps:to_list(maps:with(Keys,M)))]]
end.
scalar(A) when is_atom(A),A=/=true,A=/=false,A=/=null -> atom_to_binary(A);
scalar(V) -> V.
tag(project,1)-><<"loom-query-p1">>;
tag(project,2)-><<"loom-query-p2">>;
tag(execution,1)-><<"loom-query-e1">>;
tag(execution,2)-><<"loom-query-e2">>.
%% Common engine IDs contain a lowercase SHA-256 hex digest. Preserve arbitrary
%% binary IDs, but avoid base64-encoding their hex text three times per workflow.
b(<<"wf-",Hex:64/binary>>=B,2)->hex_b(B,<<"w:">>,Hex);
b(<<"task-",Hex:64/binary>>=B,2)->hex_b(B,<<"t:">>,Hex);
b(B,_) when is_binary(B)->base64:encode(B).
hex_b(B,Prefix,Hex)->
    try Raw=binary:decode_hex(Hex),Hex=binary:encode_hex(Raw,lowercase),
        <<Prefix/binary,(base64:encode(Raw))/binary>>
    catch error:_->base64:encode(B) end.
optional_b(undefined,_)->null;
optional_b(B,Version)->b(B,Version).
unb(<<"w:",B/binary>>)-><<"wf-",(unhex(B))/binary>>;
unb(<<"t:",B/binary>>)-><<"task-",(unhex(B))/binary>>;
unb(B) when is_binary(B)->base64:decode(B).
unhex(B)->
    Raw=base64:decode(B),32=byte_size(Raw),binary:encode_hex(Raw,lowercase).
optional_unb(null)->undefined;
optional_unb(B)->unb(B).
a(B) when is_binary(B)->binary_to_existing_atom(B,utf8).

%% Old or imported rows can still use the full native-term format.
decode(B) when is_binary(B),byte_size(B)=<4194304 ->
    try
        case B of
            <<"[\"loom-query-",_/binary>> ->
                ok=nesting(B,0,false,false),
                Json=json:decode(B), Value=decode_value(Json),
                Version=case hd(Json) of <<"loom-query-p1">>->1;<<"loom-query-e1">>->1;_->2 end,
                B=encode(Value,Version), Value;
            _ -> loom_pg_records:decode(B)
        end
    catch _:_ -> error({postgres,invalid_store_encoding}) end;
decode(_)->error({postgres,invalid_store_encoding}).

nesting(<<>>,0,false,false)->ok;
nesting(_,D,_,_) when D>16->error(depth);
nesting(<<_,T/binary>>,D,true,true)->nesting(T,D,true,false);
nesting(<<$\\,T/binary>>,D,true,false)->nesting(T,D,true,true);
nesting(<<$",T/binary>>,D,S,false)->nesting(T,D,not S,false);
nesting(<<C,T/binary>>,D,false,false) when C=:=$[;C=:=${->nesting(T,D+1,false,false);
nesting(<<C,T/binary>>,D,false,false) when C=:=$];C=:=$}->nesting(T,D-1,false,false);
nesting(<<_,T/binary>>,D,S,E)->nesting(T,D,S,E).
decode_value([Tag,Id,Status,I,[A,T,R],Host,Name,DV,PV,Rev,Created,Deadline,Updated,Finished,Steps,Ids,Statuses])
        when Tag=:=<<"loom-query-p1">>;Tag=:=<<"loom-query-p2">> ->
    W=#{instance_id=>unb(I),context=>#{scope=>#{application=>unb(A),tenant=>unb(T),resource=>unb(R)}},
        submission=>#{host_run_id=>unb(Host)},definition=>#{name=>unb(Name),definition_version=>unb(DV),policy_version=>unb(PV),
            steps=>[step(S)||S<-Steps]},revision=>Rev,created_at=>Created,deadline=>Deadline,updated_at=>Updated,
        task_ids=>maps:from_list([{unb(K),unb(V)}||[K,V]<-Ids]),statuses=>maps:from_list([{unb(K),a(V)}||[K,V]<-Statuses])},
    WithFinish=case Finished of null->W;_->W#{finished_at=>Finished} end,
    #project{id=unb(Id),status=a(Status),planning_context=#{workflow=>WithFinish}};
decode_value([Tag,Id,Project,Task,N,Status,Budget,Capacity,Intent,Usage,Corrections])
        when Tag=:=<<"loom-query-e1">>;Tag=:=<<"loom-query-e2">> ->
    R=unfield(capacity,Capacity,unfield(budget,Budget,#{})),
    R1=case Intent of true->R#{intent=>true};false->R end,
    R2=case Usage of []->R1;[U]->R1#{budget_usage=>U} end,
    R3=case Corrections of []->R2;[Cs]->R2#{budget_corrections=>[#{usage_microunits=>U}||U<-Cs]} end,
    #execution{id=unb(Id),project_id=optional_unb(Project),task_id=optional_unb(Task),attempt=N,status=a(Status),result=R3}.
step([Id,Kind,Operation,Version]) ->
    Base=#{id=>unb(Id),kind=>a(Kind)},
    case Operation of null->Base;_->Base#{operation=>unb(Operation),operation_version=>unb(Version)} end.
unfield(_,[],R)->R;
unfield(Key,[Pairs],R)->R#{Key=>maps:from_list([{a(K),unscalar(V)}||[K,V]<-Pairs])}.
unscalar(B) when is_binary(B)->a(B);
unscalar(V)->V.
