%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Stable provider-call reservations within an already admitted remote attempt.
%% Worker evidence is authorized before capture; unknown calls retain liability.
%%
%% A reservation may also take units from shared rate limiters (`rate_limits`:
%% limiter, units, optional limit_key and `settle => tokens`), all together with
%% the reservation or none (`rate_limited` with `retry_after_ms`). The first
%% capture corrects each `settle => tokens` limit by the call's actual tokens.
-module(loom_call_usage).
-include_lib("loom_store/include/loom_store.hrl").
-export([request/4, finalize/2, ancestors/2]).
-define(MAX, 9007199254740991).

request(Instance, Action, C, Cmd) ->
    case valid(Action, C, Cmd) of
        false -> err(invalid_request);
        true ->
            loom_api:command(fun() ->
                O = loom_instance:options(Instance), Store = loom_services:store(O),
                loom_store:authorized_transaction(Store,
                fun() -> lookup(O, C, Cmd, Action) end,
                fun(Snapshot) -> authorize(Action, O, C, Cmd, Snapshot) end,
                fun({ok, P, E, _, _}) -> update(Action, O, C, Cmd, P, E) end)
            end)
    end.

lookup(O, C, Cmd, Action) ->
    case loom_workflow:lookup(O, C, maps:get(workflow_id, Cmd)) of
        {ok, P} ->
            case loom_store:get(loom_services:store(O), executions, maps:get(attempt_id, Cmd)) of
                {ok, E = #execution{project_id = Id, result = #{remote_worker := R}}} when Id =:= P#project.id ->
                    case maps:get(worker_id, R, none) =:= maps:get(id, maps:get(actor, C)) andalso
                            maps:get(claim_id, R, none) =:= maps:get(claim_id, Cmd) of
                        true ->
                            Call = loom_store:get(loom_services:store(O), usage_calls,
                                {maps:get(scope, C), maps:get(call_id, Cmd)}),
                            Permissions = case Action of reserve_usage -> loom_operation:permission_snapshot(P, O,
                                maps:get(context, loom_workflow:metadata(P)), maps:get(intent, E#execution.result));
                                _ -> {ok, []} end,
                            {ok, P, E, Call, Permissions};
                        false -> err(claim_conflict)
                    end;
                _ -> err(not_found)
            end;
        Error -> Error
    end.
authorize(_, _, _, _, {error, _} = Error) -> Error;
authorize(A, O, C, Cmd, {ok, _P, E, Call, Permissions}) ->
    I = maps:get(intent, E#execution.result),
    Reservation = case Call of {ok, #usage_call{data = D}} -> maps:get(reservation, D); _ -> null end,
    case loom_authorization:check(O, A, C, I#{command => Cmd, reservation => Reservation}) of
        ok when A =:= reserve_usage -> loom_operation:authorize_permissions(Permissions, O);
        Result -> Result
    end.

update(A, O, C, Cmd, P, E) ->
    Store = loom_services:store(O), Key = {maps:get(scope, C), maps:get(call_id, Cmd)},
    Existing = loom_store:get(Store, usage_calls, Key),
    case A of
        reserve_usage -> reserve(O, Store, Key, Cmd, P, E, Existing);
        capture_usage -> capture(O, Store, Key, Cmd, E, Existing);
        usage_status -> case Existing of
            {ok, #usage_call{data = D}} -> case same_attempt(Cmd, D) of
                true -> {ok, public(D)}; false -> err(call_conflict) end;
            _ -> err(not_found)
        end
    end.

reserve(O, Store, {Sc,Id}=Key, Cmd, P, E, Existing) ->
    case loom_store_lifecycle:get(Store,Sc,history,Id) of
        none->reserve_native(O,Store,Key,Cmd,P,E,Existing);
        _->err(call_conflict)
    end.
reserve_native(O, Store, {Scope, _} = Key, Cmd, P, E, Existing) ->
    R = maps:get(remote_worker, E#execution.result),
    Live = P#project.status =:= active andalso E#execution.status =:= running andalso
        maps:get(state, R) =:= started andalso not maps:get(cancel_requested, R) andalso
        loom_clock:now_ms() < maps:get(lease_until, R),
    case {Live, Existing} of
        {false, _} -> err(lease_expired);
        {true, {ok, #usage_call{data = #{reservation := Cmd} = D}}} -> {ok, maps:get(reply, D)};
        {true, {ok, _}} -> err(call_conflict);
        {true, {error, not_found}} ->
            Calls = loom_store:usage_calls(Store, E#execution.id),
            Max = maps:get(max_microunits, Cmd), Tokens = maps:get(max_tokens, Cmd),
            Used = lists:sum([charge(D) || #usage_call{data = D} <- Calls]),
            Budget = maps:get(reserved_microunits, maps:get(budget, E#execution.result, #{}), undefined),
            AllowedTokens = lists:all(fun(Ancestor) ->
                Limits = maps:get(limits, maps:get(definition, loom_workflow:metadata(Ancestor))),
                loom_store:token_charge(Store, Ancestor#project.id) + Tokens =< maps:get(max_tokens, Limits, ?MAX)
            end, ancestors(Store, P)),
            case {length(Calls) < 128, is_integer(Budget) andalso Used + Max =< Budget, AllowedTokens} of
                {false, _, _} -> err(call_limit_reached);
                {_, false, _} -> err(call_budget_exhausted);
                {_, _, false} -> err(token_budget_exhausted);
                _ ->
                    Limits = maps:get(rate_limits, Cmd, []),
                    case loom_rate_limit:take_units(O, Store, Scope,
                            [{maps:get(limiter, L), maps:get(limit_key, L, null), maps:get(units, L)} || L <- Limits]) of
                        {wait, Ms} -> {error, #{schema_version => 1, code => rate_limited, retry_after_ms => Ms}};
                        {error, _} -> err(rate_limiter_not_configured);
                        ok ->
                            Reply = #{schema_version => 1, call_id => maps:get(call_id, Cmd),
                                max_microunits => Max, max_tokens => Tokens,
                                expires_at_unix_ms => maps:get(lease_until, R)},
                            D = (maps:with([workflow_id, attempt_id, max_microunits, max_tokens, call_id], Cmd))#{
                                reservation => Cmd, reply => Reply, rate_limits => Limits},
                            ok = loom_store:put(Store, usage_calls, #usage_call{id = Key, data = D}), {ok, Reply}
                    end
            end
    end.

capture(O, Store, {Scope, _} = Key, Cmd, E, {ok, #usage_call{data = D}}) ->
    Report = maps:with([microunits, tokens, receipt_ref], Cmd),
    case {same_attempt(Cmd, D), maps:find(settlement, D)} of
        {false, _} -> err(call_conflict);
        {true, {ok, Report}} -> {ok, public(D)};
        {true, {ok, _}} -> err(idempotency_conflict);
        {true, error} ->
            %% Token limits follow the call's real usage, once (on the first capture).
            [ok = loom_rate_limit:settle(O, Store, Scope, {maps:get(limiter, L), maps:get(limit_key, L, null)},
                maps:get(tokens, Cmd) - maps:get(units, L))
                || L <- maps:get(rate_limits, D, []), maps:get(settle, L, none) =:= tokens],
            Next = D#{settlement => Report},
            ok = loom_store:put(Store, usage_calls, #usage_call{id = Key, data = Next}),
            ok = loom_store:put(Store, executions, finalize(E, Store)),
            {ok, public(Next)}
    end;
capture(_, _, _, _, _, _) -> err(call_not_reserved).

%% Called inside settlement commits too, so a concurrent final capture cannot
%% be overwritten by a worker's older aggregate result. No double charge ledger.
finalize(E, Store) ->
    Calls = loom_store:usage_calls(Store, E#execution.id),
    case Calls of
        [] -> E;
        _ ->
            R = maps:without([budget_usage, budget_receipt, call_liability, call_usage_overflow], E#execution.result),
            Total = lists:sum([charge(D) || #usage_call{data = D} <- Calls]),
            Settled = lists:all(fun(#usage_call{data = D}) -> maps:is_key(settlement, D) end, Calls),
            Terminal = lists:member(E#execution.status, [completed, failed, cancelled, superseded, yielded]),
            case {Total > ?MAX, Settled andalso Terminal} of
                {true, _} -> E#execution{result = R#{call_usage_overflow => true}};
                {false, true} -> E#execution{result = R#{budget_usage => Total,
                    budget_receipt => <<"stable-call-ledger">>}};
                {false, false} -> E#execution{result = R#{call_liability => max(
                    maps:get(reserved_microunits, maps:get(budget, R, #{}), 0),
                    Total)}}
            end
    end.
charge(D) -> maps:get(microunits, maps:get(settlement, D, #{}), maps:get(max_microunits, D)).
same_attempt(Cmd, D) -> maps:with([workflow_id, attempt_id], Cmd) =:= maps:with([workflow_id, attempt_id], D).
public(D) -> (maps:with([call_id, max_microunits, max_tokens], D))#{schema_version => 1,
    status => case maps:is_key(settlement, D) of true -> settled; false -> reserved end,
    settlement => maps:get(settlement, D, null)}.

ancestors(Store, P) -> ancestors(Store, P, 0).
ancestors(_, _, 9) -> error(child_depth_exceeded);
ancestors(Store, P, Depth) ->
    case maps:find(orchestrated_parent, loom_workflow:metadata(P)) of
        error -> [P];
        {ok, Parent} -> {ok, Up} = loom_store:get(Store, projects, Parent), [P | ancestors(Store, Up, Depth + 1)]
    end.

valid(reserve_usage, C, #{rate_limits := Limits} = Cmd) ->
    is_list(Limits) andalso length(Limits) >= 1 andalso length(Limits) =< 8 andalso
        lists:all(fun rate_limit/1, Limits) andalso valid(reserve_usage, C, maps:remove(rate_limits, Cmd));
valid(A, C, Cmd) when is_map(C), is_map(Cmd) ->
    Common = [workflow_id, attempt_id, claim_id, call_id],
    Extra = case A of reserve_usage -> [max_microunits, max_tokens];
        capture_usage -> [microunits, tokens, receipt_ref]; usage_status -> []; _ -> [invalid] end,
    Fields = Common ++ Extra,
    element(1, loom_protocol:validate(context, C)) =:= ok andalso
        lists:sort(maps:keys(Cmd)) =:= lists:sort(Fields) andalso
        lists:all(fun(K) -> id(maps:get(K, Cmd)) end, Common ++ case A of capture_usage -> [receipt_ref]; _ -> [] end) andalso
        lists:all(fun(K) -> N = maps:get(K, Cmd), is_integer(N) andalso N >= 0 andalso N =< ?MAX end,
            Extra -- [receipt_ref]);
valid(_, _, _) -> false.
rate_limit(#{limiter := N, units := U} = L) ->
    lists:all(fun(K) -> lists:member(K, [limiter, units, limit_key, settle]) end, maps:keys(L)) andalso
        id(N) andalso is_integer(U) andalso U >= 1 andalso U =< 1000000000 andalso
        (not maps:is_key(limit_key, L) orelse id(maps:get(limit_key, L))) andalso
        lists:member(maps:get(settle, L, none), [none, tokens]);
rate_limit(_) -> false.
id(B) -> is_binary(B) andalso byte_size(B) > 0 andalso byte_size(B) =< 256 andalso unicode:characters_to_binary(B) =:= B.
err(Code) -> loom_workflow:error_result(Code).
