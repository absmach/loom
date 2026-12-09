%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Named pools are trusted, finite host configuration, never tenant-derived atoms.
-module(loom_pg_pool).
-export([start/2, stop/1, with_connection/2]).

start(Name,Input) when is_atom(Name) ->
    case loom_pg_config:validate(Input) of
        {ok,C} ->
            {ok,_} = application:ensure_all_started(pooler),
            Config = #{name => Name, init_count => maps:get(pool_size,C), max_count => maps:get(pool_size,C),
                queue_max => maps:get(queue_max,C),
                member_start_timeout => {maps:get(connect_timeout_ms,C)+1000,ms},
                start_mfa => {loom_pg_connection,start_link,[C]}},
            case loom_pg_migrations:check(C) of
                {ok,_} ->
                    case pooler:new_pool(Config) of
                        {ok,_} -> {ok,#{name => Name, config => C}};
                        _ -> {error,pool_unavailable}
                    end;
                Error -> Error
            end;
        Error -> Error
    end;
start(_,_) -> {error,invalid_pool_name}.

stop(#{name := Name}) -> pooler:rm_pool(Name).

with_connection(#{name := Name,config := C},Fun) when is_function(Fun,1) ->
    try pooler:take_member(Name,maps:get(checkout_timeout_ms,C)) of
        error_no_members -> {error,pool_timeout};
        P ->
            %% A borrower exit(normal) is considered healthy by pooler. Monitor it
            %% independently: its connection must die even on a normal early exit.
            Owner = self(), Token = make_ref(),
            Guard = spawn(fun() -> guard(Owner,P,Token,maps:get(transaction_timeout_ms,C)+1000) end),
            try
                %% Also reset on checkout: pooler may observe a normal borrower
                %% death before our guard does. Never expose its session state.
                case loom_pg_connection:reset(P,C) of
                    ok -> Fun(P);
                    _ -> {error,postgres_unavailable}
                end
            of
                Value ->
                    case loom_pg_connection:reset(P,C) of
                        ok -> Guard ! {done,Token}, release(Name,P,ok), Value;
                        _ -> Guard ! {done,Token}, release(Name,P,fail), Value
                    end
            catch Class:Reason:Stack ->
                Guard ! {done,Token}, release(Name,P,fail),
                erlang:raise(Class,Reason,Stack)
            end
    catch exit:_ -> {error,pool_unavailable} end.

guard(Owner,P,Token,Timeout) ->
    M = monitor(process,Owner),
    receive
        {done,Token} -> demonitor(M,[flush]), ok;
        {'DOWN',M,process,Owner,_} -> exit(P,kill)
    after Timeout -> exit(P,kill)
    end.

%% Cleanup failure cannot retract a COMMIT acknowledgement already received.
release(Name,P,Status) ->
    try pooler:return_member(Name,P,Status)
    catch _:_ -> exit(P,kill), ok end.
