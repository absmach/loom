%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% PG-1 internal connection primitives, not an enabled workflow backend.
-module(loom_pg_connection).
-export([open/1, start_link/1, configure/2, reset/2, query/3]).

open(Input) ->
    case loom_pg_config:validate(Input) of
        {ok,C} -> connect(C,false);
        Error -> Error
    end.

start_link(C) -> connect(C,true).

connect(C,Link) ->
    %% epgsql links before its handshake and TLS rejection can exit abnormally.
    %% Isolate startup so authentication/network errors cannot kill the caller.
    Owner=self(), Token=make_ref(),
    {Worker,M}=spawn_monitor(fun()->connector(Owner,Token,C) end),
    receive
        {Token,{ok,P}} ->
            case Link of true -> link(P); false -> ok end,
            Worker!{accepted,Token}, demonitor(M,[flush]), {ok,P};
        {Token,Error} -> demonitor(M,[flush]), Error;
        {'DOWN',M,process,Worker,_} -> {error,postgres_unavailable}
    after maps:get(connect_timeout_ms,C)+1000 ->
        exit(Worker,kill), demonitor(M,[flush]), {error,postgres_unavailable}
    end.

connector(Owner,Token,C) ->
    process_flag(trap_exit,true),
    M=monitor(process,Owner),
    try epgsql:connect(loom_pg_config:connection(C)) of
        {ok,P} ->
            case configure(P,C) of
                ok ->
                    Owner!{Token,{ok,P}},
                    receive
                        {accepted,Token} -> unlink(P);
                        {'DOWN',M,process,Owner,_} -> epgsql:close(P)
                    after 1000 -> epgsql:close(P)
                    end;
                Error -> epgsql:close(P), Owner!{Token,Error}
            end;
        _ -> Owner!{Token,{error,postgres_unavailable}}
    catch
        throw:{loom_pg,Reason} -> Owner!{Token,{error,Reason}};
        _:_ -> Owner!{Token,{error,postgres_unavailable}}
    after
        %% Successful handoff unlinks the connection. Clean any leftover child
        %% even if type-cache initialization or configuration raised unexpectedly.
        {links,Links}=process_info(self(),links),
        [exit(Child,kill) || Child <- Links]
    end.

configure(P,C) ->
    case query(P, "SELECT current_setting('server_version_num')::integer, "
        "current_setting('fsync'), current_setting('full_page_writes'), pg_is_in_recovery()", []) of
        {ok,_,[{V,<<"on">>,<<"on">>,false}]} when V >= 180000, V < 190000 ->
            Settings = [{"statement_timeout",maps:get(statement_timeout_ms,C)},
                {"lock_timeout",maps:get(lock_timeout_ms,C)},
                {"idle_in_transaction_session_timeout",maps:get(transaction_timeout_ms,C)},
                {"transaction_timeout",maps:get(transaction_timeout_ms,C)}],
            Values = [{K,integer_to_binary(N)} || {K,N} <- Settings] ++
                [{"application_name",<<"loom">>},{"synchronous_commit",<<"on">>},{"search_path",<<"pg_catalog">>},{"timezone",<<"UTC">>}],
            %% Restore every session setting on each checkout/return, but send
            %% the fixed configuration in one round trip instead of eight.
            {Keys,Configured}=lists:unzip([{list_to_binary(K),SettingValue} || {K,SettingValue}<-Values]),
            case query(P,"SELECT pg_catalog.set_config(k,v,false) FROM "
                "ROWS FROM(pg_catalog.unnest($1::text[]),pg_catalog.unnest($2::text[])) AS settings(k,v)",[Keys,Configured]) of
                {ok,_,Rows} when length(Rows)=:=length(Values) -> ok;
                _ -> {error,postgres_unavailable}
            end;
        {ok,_,_} -> {error,unsupported_postgres_profile};
        _ -> {error,postgres_unavailable}
    end.

reset(P,C) ->
    case {query(P,"ROLLBACK",[]), query(P,"DISCARD ALL",[])} of
        {{ok,_,_},{ok,_,_}} -> configure(P,C);
        _ -> {error,postgres_unavailable}
    end.

%% Vendor errors contain SQL and server details: expose only an allowlisted class.
query(P,Sql,Params) ->
    try epgsql:equery(P,Sql,Params) of
        {error,{error,_,Code,_,_,_}} -> {error,class(Code)};
        {error,_} -> {error,postgres_unavailable};
        R -> R
    catch _:_ -> {error,postgres_unavailable} end.
class(<<"57014">>) -> statement_timeout;
class(<<"55P03">>) -> lock_timeout;
class(<<"42501">>) -> forbidden;
class(<<"40001">>) -> serialization_failure;
class(<<"40P01">>) -> deadlock;
class(<<"23505">>) -> conflict;
class(_) -> postgres_error.
