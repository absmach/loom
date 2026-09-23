%% Process-local pinned transactions. Only database-only callbacks may be retried.
-module(loom_pg_tx).
-export([run/3, authorized/4, query/3, writable/1, active/0]).
-define(AUTHORIZING,loom_pg_authorizing).
-define(KEY,loom_pg_transaction).
-define(LOCK_NAMESPACE,2147483101).

active() -> erlang:get(?KEY) =/= undefined orelse loom_pg_host_tx:active().
run(H,Mode,Fun) ->
    case erlang:get(?KEY) of
        undefined -> outside_authorization(), outer(H,Mode,Fun);
        #{handle:=H,mode:=Outer} ->
            case {Outer,Mode} of {read,write}->fail(read_only_transaction); _->Fun() end;
        _ -> fail(incompatible_transaction)
    end.
%% The instance writer lock spans snapshot, policy and commit. Only database
%% callbacks run inside retryable transactions; policy runs once after waiting.
authorized(H,Read,Authorize,Write) ->
    case active() of true->fail(incompatible_transaction);false->ok end,
    outside_authorization(),
    outer(H,write,{authorized,Read,Authorize,Write}).
outside_authorization() ->
    case loom_pg_host_tx:active() of true->fail(incompatible_transaction);false->ok end,
    case erlang:get(?AUTHORIZING) of true->fail(authorization_reentry);_->ok end.

outer(H={loom_store_pg,#{pool:=Pool}},Mode,Fun) ->
    Deadline=erlang:monotonic_time(millisecond)+maps:get(transaction_timeout_ms,maps:get(config,Pool)),
    case loom_pg_pool:with_connection(Pool,fun(P)->admit(H,P,Mode,Fun,Deadline) end) of
        {value,Value}->Value;
        {error,R}->fail(R)
    end.

%% Queue this instance's writers BEFORE taking a SERIALIZABLE snapshot. Waiting
%% on FOR UPDATE after BEGIN otherwise starts each queued writer with a stale
%% snapshot, exhausting bounded retries during ordinary engine concurrency.
%% This is separate from the dedicated ownership lock; it grants no authority.
%% Borrower death/pool discard releases the session lock, including failed unlock.
admit(H={loom_store_pg,#{lock_id:=Lock}},P,write,Fun,Deadline) ->
    case loom_pg_connection:query(P,"SELECT pg_advisory_lock(2147483100,$1::integer)",[Lock]) of
        {ok,_,_} ->
            try execute(H,P,write,Fun,Deadline)
            after loom_pg_connection:query(P,"SELECT pg_advisory_unlock(2147483100,$1::integer)",[Lock]) end;
        {error,R} -> fail(R)
    end;
admit(H,P,read,Fun,Deadline) -> execute(H,P,read,Fun,Deadline).

execute(H,P,write,{authorized,Read,Authorize,Write},Deadline) ->
    {value,Snapshot}=attempt(H,P,read,Read,3,Deadline),
    erlang:put(?AUTHORIZING,true),
    Decision=try Authorize(Snapshot) after erlang:erase(?AUTHORIZING) end,
    case Decision of
        ok -> attempt(H,P,write,fun()->Write(Snapshot) end,3,Deadline);
        Error -> {value,Error}
    end;
execute(H,P,Mode,Fun,Deadline) -> attempt(H,P,Mode,Fun,3,Deadline).

attempt(H,P,Mode,Fun,N,Deadline) ->
    within(Deadline),
    Begin=case Mode of write->"BEGIN ISOLATION LEVEL SERIALIZABLE";
        read->"BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY" end,
    erlang:put(?KEY,#{handle=>H,connection=>P,mode=>Mode,deadline=>Deadline,phase=>body}),
    Result=try
        query(H,Begin,[]),
        guard(H,Mode),
        Value=Fun(),
        guard(H,Mode),
        %% The only COMMIT is here, never inside a store callback.
        erlang:put(?KEY,(erlang:get(?KEY))#{phase=>commit}),
        case loom_pg_connection:query(P,"COMMIT",[]) of
            {ok,_,_}->{value,Value};
            {error,R} when R=:=serialization_failure;R=:=deadlock -> fail(R);
            _ -> exit(P,kill),fail(commit_unknown)
        end
    catch
        error:{postgres,R0}:Stack ->
            Rolled=loom_pg_connection:query(P,"ROLLBACK",[]),
            case {R0,Rolled} of
                {Retry,{ok,_,_}} when Retry=:=serialization_failure;Retry=:=deadlock -> {retry,Retry};
                _ -> erlang:raise(error,{postgres,R0},Stack)
            end;
        Class:Reason:Stack ->
            _=loom_pg_connection:query(P,"ROLLBACK",[]),erlang:raise(Class,Reason,Stack)
    after erlang:erase(?KEY) end,
    case Result of
        {retry,_} when N>1 -> attempt(H,P,Mode,Fun,N-1,Deadline);
        {retry,R1} -> fail({retry_exhausted,R1});
        _ -> Result
    end.

query(H,Sql,Params) ->
    case erlang:get(?KEY) of
        #{handle:=H,connection:=P,deadline:=D} ->
            within(D),
            case loom_pg_connection:query(P,Sql,Params) of
                {error,R}->fail(R); Result->Result end;
        _ -> fail(transaction_required)
    end.
writable(H) ->
    case erlang:get(?KEY) of
        #{handle:=H,mode:=write}->ok;
        _->fail(read_only_transaction)
    end.
guard(H={loom_store_pg,#{instance:=Id,epoch:=Epoch,session:=Session,lock_id:=Lock,owner:=Owner}},Mode) ->
    case is_process_alive(Owner) of true->ok;false->fail(owner_lost) end,
    LockSQL=case Mode of write->" FOR UPDATE"; read->"" end,
    case query(H,["SELECT owner_epoch,owner_backend_pid,activation FROM loom.instances WHERE instance_id=$1",LockSQL],[Id]) of
        {ok,_,[{Epoch,Session,<<"ready">>}]} -> ok;
        _ -> fail(stale_owner)
    end,
    case query(H,"SELECT EXISTS(SELECT 1 FROM pg_locks WHERE locktype='advisory' AND pid=$1 "
        "AND classid=$2::oid AND objid=$3::oid AND objsubid=2 AND granted "
        "AND database=(SELECT oid FROM pg_database WHERE datname=current_database()))",[Session,?LOCK_NAMESPACE,Lock]) of
        {ok,_,[{true}]} -> ok;
        _ -> fail(owner_lost)
    end.
within(D) -> case erlang:monotonic_time(millisecond)<D of true->ok; false->fail(transaction_timeout) end.
fail(R) -> error({postgres,R}).
