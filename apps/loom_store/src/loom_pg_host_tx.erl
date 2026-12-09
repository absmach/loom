%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Host SQL and receipts share one borrowed connection. Contexts are process-local,
%% callback-scoped capabilities. Never retry a host callback automatically.
-module(loom_pg_host_tx).
-export([run/2, query/3, active/0, abort/1]).
-define(KEY, loom_pg_host_transaction).

active() -> erlang:get(?KEY) =/= undefined.
run(Pool, Fun) ->
    case active() orelse loom_pg_tx:active() of
        true -> {error, nested_transaction};
        false ->
            try loom_pg_pool:with_connection(Pool, fun(P) -> transaction(Pool, P, Fun) end)
            catch _:_ -> {error, transaction_failed} end
    end.
transaction(#{config := Config}, P, Fun) ->
    Token = {?MODULE, make_ref()},
    Deadline = erlang:monotonic_time(millisecond) + maps:get(transaction_timeout_ms, Config),
    erlang:put(?KEY, #{token => Token, connection => P, deadline => Deadline, failed => false}),
    try
        sql(P, "BEGIN", []),
        Value = Fun(Token),
        usable(Token),
        %% Once COMMIT is sent, failure is ambiguous and must never replay Fun.
        case loom_pg_connection:query(P, "COMMIT", []) of
            {ok, _, _} -> {ok, Value};
            _ -> exit(P, kill), {error, durability_unknown}
        end
    catch
        throw:{loom_host_transaction, Reason} -> rollback(P), {error, Reason};
        _:_ -> rollback(P), {error, transaction_failed}
    after erlang:erase(?KEY) end.

query(Token, SQL, Params) ->
    #{connection := P} = usable(Token),
    %% Extended-query protocol accepts a single statement. Do not expose BEGIN,
    %% COMMIT, ROLLBACK, CALL or session configuration through the callback API.
    %% This is a trusted host API, not a sandbox for untrusted SQL/functions.
    Allowed = try re:run(iolist_to_binary(SQL), <<"^\\s*(SELECT|INSERT|UPDATE|DELETE|WITH)\\s">>,
            [caseless, {capture, none}]) catch _:_ -> invalid end,
    case Allowed of
        match -> sql(P, SQL, Params);
        _ -> abort(invalid_statement)
    end.
usable(Token) ->
    case erlang:get(?KEY) of
        #{token := Token, deadline := D, failed := false} = Context ->
            case erlang:monotonic_time(millisecond) < D of
                true -> Context; false -> abort(transaction_timeout)
            end;
        _ -> abort(invalid_transaction_context)
    end.
sql(P, SQL, Params) ->
    case loom_pg_connection:query(P, SQL, Params) of
        {error, Reason} -> abort(Reason);
        Value -> Value
    end.
abort(Reason) ->
    %% A rescued query error must still prevent receipt/business writes committing.
    case erlang:get(?KEY) of
        undefined -> ok;
        Context -> erlang:put(?KEY, Context#{failed => true})
    end,
    throw({loom_host_transaction, Reason}).
rollback(P) ->
    case loom_pg_connection:query(P, "ROLLBACK", []) of
        {ok, _, _} -> ok; _ -> exit(P, kill)
    end.
