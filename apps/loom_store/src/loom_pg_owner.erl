%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% One dedicated session per instance, independent of the transaction pool.
%% The parent owns its lifetime. Losing the session is fail-stop, never reconnect.
-module(loom_pg_owner).
-behaviour(gen_server).
-export([available/2, start/2, stop/1, handle/1, init/1, handle_call/3, handle_cast/2,
    handle_info/2, terminate/2, code_change/3]).
-define(LOCK_NAMESPACE,2147483101).

%% Advisory probe only. The dedicated lock in acquire/2 remains authoritative.
available(Config, Id) when is_binary(Id), byte_size(Id) > 0, byte_size(Id) =< 256 ->
    case loom_pg_connection:open(Config) of
        {ok, P} ->
            Caller = self(), Token = make_ref(),
            Watch = spawn(fun() ->
                Ref = monitor(process, Caller),
                receive {done, Token} -> demonitor(Ref, [flush]);
                    {'DOWN', Ref, process, Caller, _} -> exit(P, kill) end
            end),
            try loom_pg_connection:query(P,
                "SELECT NOT EXISTS(SELECT 1 FROM loom.instances i JOIN pg_locks l "
                "ON l.pid=i.owner_backend_pid AND l.classid=$2::oid AND l.objid=i.owner_lock_id::oid "
                "AND l.locktype='advisory' AND l.objsubid=2 AND l.granted "
                "AND l.database=(SELECT oid FROM pg_database WHERE datname=current_database()) "
                "WHERE i.instance_id=$1)", [Id, ?LOCK_NAMESPACE]) of
                {ok, _, [{Available}]} -> {ok, Available};
                {error, Reason} -> {error, Reason}
            after Watch ! {done, Token}, epgsql:close(P) end;
        Error -> Error
    end;
available(_, _) -> {error, invalid_instance_id}.

start(Id,Pool) -> gen_server:start(?MODULE,{self(),Id,Pool},[]).
stop(P) -> try gen_server:stop(P) catch exit:_ -> ok end.
handle(P) -> gen_server:call(P,handle).

init({Parent,Id,Pool=#{config:=C}}) ->
    process_flag(trap_exit,true), monitor(process,Parent),
    case loom_pg_connection:open(C) of
        {ok,P} ->
            link(P),
            try acquire(P,Id) of
                {Epoch,Backend,Lock} ->
                    {ok,Gate}=loom_pg_writer_gate:start_link(self()),
                    H={loom_store_pg,#{instance=>Id,pool=>Pool,owner=>self(),epoch=>Epoch,
                        session=>Backend,lock_id=>Lock,writer_gate=>Gate}},
                    erlang:send_after(250,self(),probe),
                    {ok,#{parent=>Parent,connection=>P,handle=>H,config=>C,gate=>Gate}}
            catch throw:Reason -> epgsql:close(P),{stop,Reason};
                  _:_ -> epgsql:close(P),{stop,postgres_unavailable} end;
        {error,Reason} -> {stop,Reason}
    end.

acquire(P,Id) ->
    {ok,Empty}=loom_pg_codec:encode(#{}),
    _=q(P,"INSERT INTO loom.instances(instance_id,activation,payload) VALUES ($1,'ready',$2) ON CONFLICT DO NOTHING",[Id,Empty]),
    {ok,_,[{Lock,Activation}]}=q(P,"SELECT owner_lock_id,activation FROM loom.instances WHERE instance_id=$1",[Id]),
    case Activation of <<"ready">> -> ok; _ -> throw(instance_not_ready) end,
    case q(P,"SELECT pg_try_advisory_lock($1::integer,$2::integer)",[?LOCK_NAMESPACE,Lock]) of
        {ok,_,[{true}]} -> ok;
        _ -> throw(instance_owned)
    end,
    q(P,"BEGIN",[]),
    {ok,_,[{Epoch,<<"ready">>}]}=q(P,"SELECT owner_epoch,activation FROM loom.instances WHERE instance_id=$1 FOR UPDATE",[Id]),
    {ok,_,[{Backend}]}=q(P,"SELECT pg_backend_pid()",[]),
    {ok,1}=q(P,"UPDATE loom.instances SET owner_epoch=$2,owner_backend_pid=$3 WHERE instance_id=$1",[Id,Epoch+1,Backend]),
    q(P,"COMMIT",[]), {Epoch+1,Backend,Lock}.

handle_call(handle,_,S) -> {reply,maps:get(handle,S),S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(_,S) -> {noreply,S}.
handle_info({'DOWN',_,process,Parent,_},S=#{parent:=Parent}) -> {stop,normal,S};
handle_info({'EXIT',P,_},S=#{connection:=P}) -> lost(S);
handle_info({'EXIT',G,_},S=#{gate:=G}) -> lost(S);
handle_info(probe,S=#{connection:=P,config:=C}) ->
    %% A separate watchdog also bounds a black-holed heartbeat socket.
    Watch=spawn(fun()-> receive done->ok after maps:get(connect_timeout_ms,C)->exit(P,kill) end end),
    Result=loom_pg_connection:query(P,"SELECT 1",[]), Watch!done,
    case Result of
        {ok,_,[{1}]} -> erlang:send_after(250,self(),probe),{noreply,S};
        _ -> lost(S)
    end;
handle_info(_,S) -> {noreply,S}.
lost(S=#{parent:=Parent}) -> Parent!{loom_pg_owner_lost,self()}, {stop,normal,S}.
terminate(_,#{connection:=P}) -> epgsql:close(P),ok;
terminate(_,_) -> ok.
code_change(_,S,_) -> {ok,S}.
q(P,Sql,Args) -> case loom_pg_connection:query(P,Sql,Args) of
    {error,R} -> throw(R); R -> R end.
