%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Trusted host configuration only. No environment/URL parsing or secret logging.
%%
%% `tls`: `verify` (the default) checks the server's certificate and name;
%% `local` connects without TLS to 127.0.0.1 or ::1 only; `off` connects without
%% TLS to a host on a private network: a loopback, RFC 1918 or IPv6 unique-local
%% address. A host name is resolved when each connection opens and every address
%% it gives must be private, so a name that moves to a public address cannot take
%% the password and data there in plain text.
-module(loom_pg_config).
-export([validate/1, connection/1, private/1]).

validate(C) when is_map(C) ->
    try
        Allowed = [host, port, database, username, password, tls, cacertfile,
            connect_timeout_ms, statement_timeout_ms, lock_timeout_ms,
            checkout_timeout_ms, transaction_timeout_ms, pool_size, queue_max],
        true = lists:all(fun(K) -> lists:member(K, Allowed) end, maps:keys(C)),
        Host = string_value(maps:get(host, C)), Db = string_value(maps:get(database, C)),
        User = string_value(maps:get(username, C)),
        Password = case maps:get(password, C) of
            F when is_function(F, 0) -> F;
            P when is_binary(P), byte_size(P) > 0 -> fun() -> P end
        end,
        TLS = maps:get(tls, C, verify),
        true = TLS =:= verify orelse (TLS =:= local andalso lists:member(Host, ["127.0.0.1", "::1"]))
            orelse (TLS =:= off andalso private_host(Host)),
        CA = maps:get(cacertfile, C, undefined),
        true = CA =:= undefined orelse (TLS =:= verify andalso filelib:is_regular(CA)),
        Defaults = #{port => 5432, connect_timeout_ms => 5000, statement_timeout_ms => 5000,
            lock_timeout_ms => 2000, checkout_timeout_ms => 1000, transaction_timeout_ms => 15000,
            pool_size => 4, queue_max => 32},
        N = maps:merge(Defaults, C),
        lists:foreach(fun({K, Max}) -> V = maps:get(K, N), true = is_integer(V) andalso V > 0 andalso V =< Max end,
            [{port,65535},{connect_timeout_ms,30000},{statement_timeout_ms,60000},
             {lock_timeout_ms,60000},{checkout_timeout_ms,30000},{transaction_timeout_ms,120000},
             {pool_size,64},{queue_max,256}]),
        true = maps:get(lock_timeout_ms,N) =< maps:get(statement_timeout_ms,N),
        {ok, N#{host => Host, database => Db, username => User, password => Password, tls => TLS}}
    catch _:_ -> {error, invalid_postgres_config} end;
validate(_) -> {error, invalid_postgres_config}.

string_value(B) when is_binary(B), byte_size(B) > 0, byte_size(B) =< 256 ->
    true = unicode:characters_to_binary(B) =:= B,
    nomatch = binary:match(B, <<0>>), binary_to_list(B);
string_value(L) when is_list(L) -> string_value(unicode:characters_to_binary(L)).

connection(C) ->
    Base = #{host => maps:get(host,C), port => maps:get(port,C), database => maps:get(database,C),
        username => maps:get(username,C), password => maps:get(password,C),
        timeout => maps:get(connect_timeout_ms,C), application_name => "loom", nulls => [null]},
    case maps:get(tls,C) of
        local -> Base#{ssl => false};
        off -> Base#{host => private_address(maps:get(host,C)), ssl => false};
        verify ->
            Roots = case maps:get(cacertfile,C,undefined) of
                undefined -> {cacerts, public_key:cacerts_get()};
                Path -> {cacertfile, Path}
            end,
            Base#{ssl => required, ssl_opts => [Roots, {verify,verify_peer},
                {server_name_indication,maps:get(host,C)},
                {customize_hostname_check,[{match_fun,public_key:pkix_verify_hostname_match_fun(https)}]}]}
    end.

%% Valid for `off`: a private address, or a name (checked when connecting).
private_host(Host) ->
    case inet:parse_address(Host) of
        {ok, Ip} -> private(Ip);
        {error, _} -> true
    end.

%% The address to connect to without TLS: the host's, when every address it has is
%% private. Throws {loom_pg, Reason}, which the connection reports as the error.
private_address(Host) ->
    Addresses = case inet:parse_address(Host) of
        {ok, Ip} -> [Ip];
        {error, _} -> [A || Family <- [inet, inet6], {ok, As} <- [inet:getaddrs(Host, Family)], A <- As]
    end,
    case {Addresses, lists:all(fun private/1, Addresses)} of
        {[], _} -> throw({loom_pg, postgres_unavailable});
        {[First | _], true} -> First;
        {_, false} -> throw({loom_pg, postgres_host_not_private})
    end.

%% Loopback, RFC 1918 and IPv6 unique-local (fc00::/7) addresses, and IPv4 ones
%% mapped into IPv6.
private({127, _, _, _}) -> true;
private({10, _, _, _}) -> true;
private({172, B, _, _}) when B >= 16, B =< 31 -> true;
private({192, 168, _, _}) -> true;
private({0, 0, 0, 0, 0, 0, 0, 1}) -> true;
private({0, 0, 0, 0, 0, 16#ffff, AB, CD}) -> private({AB bsr 8, AB band 255, CD bsr 8, CD band 255});
private({A, _, _, _, _, _, _, _}) when A band 16#fe00 =:= 16#fc00 -> true;
private(_) -> false.
