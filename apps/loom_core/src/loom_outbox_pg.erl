%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Opt-in HOST sender ledger for a qualified deduplicating/fencing receiver.
%% No automatic dispatcher, network transport or workflow state changes.
-module(loom_outbox_pg).
-export([open/3, enqueue/3, request_cancel/2, inspect/2, pending/2, dispatch/3]).

open(Pool, Namespace, Options) when is_map(Pool), is_binary(Namespace),
        byte_size(Namespace) > 0, byte_size(Namespace) =< 256, is_map(Options) ->
    Config = maps:merge(#{limit => 4096, max_attempts => 8, retry_delay_ms => 1000, timeout_ms => 5000}, Options),
    case valid_config(Config) of
        false -> {error, invalid_options};
        true ->
            loom_pg_host_tx:run(Pool, fun(Tx) ->
                q(Tx, "INSERT INTO loom.outbox_namespaces(namespace,capacity,retained_count,payload) "
                    "VALUES($1,$2,0,$3) ON CONFLICT DO NOTHING",
                    [Namespace, maps:get(limit, Config), encode(Config)]),
                case config({Tx, Namespace}) of
                    Config -> {?MODULE, Pool, Namespace};
                    _ -> abort(incompatible_namespace)
                end
            end)
    end;
open(_, _, _) -> {error, invalid_options}.

valid_config(#{limit := Limit, max_attempts := Attempts, retry_delay_ms := Delay,
        timeout_ms := Timeout} = C) ->
    map_size(C) =:= 4 andalso is_integer(Limit) andalso Limit >= 1 andalso Limit =< 4096
        andalso is_integer(Attempts) andalso Attempts >= 1 andalso Attempts =< 32
        andalso is_integer(Delay) andalso Delay >= 0 andalso Delay =< 60000
        andalso is_integer(Timeout) andalso Timeout >= 1 andalso Timeout =< 5000;
valid_config(_) -> false.


enqueue(H, E, Destination) when is_binary(Destination), byte_size(Destination) > 0,
        byte_size(Destination) =< 256 ->
    case unicode:characters_to_binary(Destination, utf8, utf8) of
        Destination -> with_envelope(H, E, fun(Table, Key, Digest) ->
            case read(Table, Key) of
                missing ->
                    case now_ms() < maps:get(deadline_unix_ms, E) of true -> ok; false -> abort(deadline_exceeded) end,
                    reserve(Table),
                    R = #{version => 1, binding => Digest, envelope => E, destination => Destination,
                        intent => deliver, state => pending, attempts => 0, fence_attempts => 0, claim_epoch => 0,
                        next_attempt_unix_ms => 0, lease => undefined, result => undefined, last_error => none},
                    save(Table, Key, R), snapshot(R);
                #{binding := Digest, destination := Destination} = R -> snapshot(R);
                _ -> abort(binding_conflict)
            end
        end);
        _ -> {error, invalid_destination}
    end;
enqueue(_, _, _) -> {error, invalid_destination}.

inspect(H, E) -> with_envelope(H, E, fun(Table, Key, Digest) -> snapshot(existing(Table, Key, Digest)) end).

request_cancel(H, E) -> with_envelope(H, E, fun(Table, Key, Digest) ->
    R = existing(Table, Key, Digest),
    case R of
        #{state := settled} -> snapshot(R);
        #{intent := fence} -> snapshot(R);
        _ ->
            %% An old delivery may still reach the receiver. Its acknowledgement
            %% cannot overwrite cancellation intent; the receiver decides the winner.
            New = R#{intent => fence, state => uncertain, lease => undefined,
                next_attempt_unix_ms => 0, last_error => none},
            save(Table, Key, New), snapshot(New)
    end
end).

pending(H, Limit) when is_integer(Limit), Limit >= 1, Limit =< 100 ->
    with_handle(H, fun(Table = {Tx, Namespace}) ->
        C = config(Table), Now = now_ms(),
        %% The indexed projection excludes settled/exhausted rows and delays live
        %% leases. Fetch at most the caller's limit, never materialize the ledger.
        {ok, _, Rows} = q(Tx, "SELECT operation_key,binding,state,next_due_at_ms,claim_expires_at_ms,codec_version,payload "
            "FROM loom.outbox WHERE namespace=$1 AND next_due_at_ms<=$2 "
            "ORDER BY next_due_at_ms,operation_key LIMIT $3", [Namespace, Now, Limit]),
        [begin R = decode_row(Row, C),
            case ready(R, C, Now) of ok -> snapshot(R); _ -> abort(incompatible_record) end
        end || Row <- Rows]
    end);
pending(_, _) -> {error, invalid_options}.

dispatch(H, E, #{authorize := Authorize, deliver := Deliver, verify := Verify} = Callbacks)
        when is_function(Authorize, 3), is_function(Deliver, 3), is_function(Verify, 4), map_size(Callbacks) =:= 3 ->
    Token = crypto:strong_rand_bytes(16),
    case with_envelope(H, E, fun(Table, Key, Digest) -> claim(Table, Key, Digest, Token) end) of
        {ok, {settled, R}} -> {ok, snapshot(R)};
        {ok, {claimed, R, C}} ->
            Timeout = maps:get(timeout_ms, C),
            Result = bounded(fun() -> invoke(H, E, R, Token, Callbacks) end, Timeout),
            with_envelope(H, E, fun(Table, Key, Digest) -> finish(Table, Key, Digest, Token, Result, C) end);
        Error -> Error
    end;
dispatch(_, _, _) -> {error, invalid_callbacks}.

claim(Table, Key, Digest, Token) ->
    R = existing(Table, Key, Digest), C = config(Table), Now = now_ms(),
    case maps:get(state, R) of
        settled -> {settled, R};
        _ ->
            case ready(R, C, Now) of ok -> ok; Code -> abort(Code) end,
            Action = action(R, Now), Counter = counter(R),
            Epoch = maps:get(claim_epoch, R) + 1,
            Lease = #{token => Token, epoch => Epoch, action => Action, until_unix_ms => Now + maps:get(timeout_ms, C) + 1000},
            New = R#{state => uncertain, claim_epoch => Epoch, Counter => maps:get(Counter, R) + 1, lease => Lease},
            save(Table, Key, New), {claimed, New, C}
    end.

ready(#{state := settled}, _, _) -> settled;
ready(#{lease := #{until_unix_ms := Until}}, _, Now) when Until > Now -> busy;
ready(#{next_attempt_unix_ms := Due}, _, Now) when Due > Now -> not_due;
ready(R, C, _) -> case maps:get(counter(R), R) < maps:get(max_attempts, C) of
    true -> ok; false -> attempts_exhausted
end.

counter(#{intent := fence}) -> fence_attempts;
counter(_) -> attempts.

action(#{intent := fence}, _) -> fence;
action(#{result := #{outcome := running}}, _) -> inspect;
action(#{envelope := #{deadline_unix_ms := Deadline}}, Now) when Deadline =< Now -> inspect;
action(_, _) -> deliver.

invoke(H, E, R, Token, #{authorize := Authorize, deliver := Deliver, verify := Verify}) ->
    #{destination := D, lease := #{action := Action}} = R,
    case Authorize(Action, D, E) of
        ok ->
            case current(H, E, Token, Action) of
                ok ->
                    case Deliver(Action, D, E) of
                        {ok, Result} ->
                            case valid_result(E, Result) of
                                true ->
                                    case Verify(Action, D, E, Result) of
                                        true -> case Authorize(Action, D, E) of
                                            ok -> {ok, Result}; _ -> {error, forbidden}
                                        end;
                                        _ -> {error, unverified_result}
                                    end;
                                false -> {error, invalid_result}
                            end;
                        _ -> {error, delivery_failed}
                    end;
                Error -> Error
            end;
        _ -> {error, forbidden}
    end.

current(H, E, Token, Action) ->
    case with_envelope(H, E, fun(Table, Key, Digest) ->
        R = existing(Table, Key, Digest),
        case maps:get(lease, R) of
            #{token := Token, until_unix_ms := Until} ->
                case Until > now_ms() of true -> ok; false -> abort(stale_delivery) end;
            _ -> abort(stale_delivery)
        end,
        case Action =:= deliver andalso now_ms() >= maps:get(deadline_unix_ms, E) of
            true -> abort(deadline_exceeded); false -> ok
        end
    end) of {ok, ok} -> ok; Error -> Error end.

valid_result(E, R) ->
    case loom_protocol:validate_result(E, R) of
        {ok, #{outcome := O, receipt_ref := _}} when O =:= running; O =:= completed; O =:= cancelled -> true;
        _ -> false
    end.

finish(Table, Key, Digest, Token, Result, C) ->
    R = existing(Table, Key, Digest),
    case maps:get(lease, R) of
        #{token := Token, until_unix_ms := Until} ->
            case Until > now_ms() of true -> ok; false -> abort(stale_delivery) end;
        _ -> abort(stale_delivery)
    end,
    New = case Result of
        {ok, Evidence = #{outcome := O}} ->
            State = case O of running -> uncertain; _ -> settled end,
            R#{state => State, result => Evidence, last_error => none};
        {error, Code} -> R#{state => uncertain, last_error => Code}
    end,
    Saved = New#{lease => undefined, next_attempt_unix_ms => now_ms() + maps:get(retry_delay_ms, C)},
    save(Table, Key, Saved), snapshot(Saved).

%% A guardian bounds all host callbacks and kills the local worker if its caller
%% exits. Neither event proves a transmitted remote request stopped.
bounded(Fun, Timeout) ->
    Parent = self(), Ref = make_ref(),
    {Guardian, Monitor} = spawn_monitor(fun() ->
        ParentMonitor = monitor(process, Parent), Owner = self(),
        {Worker, WorkerMonitor} = spawn_monitor(fun() ->
            Result = try Fun() catch _:_ -> {error, callback_failed} end,
            Owner ! {Ref, Result}
        end),
        receive
            {Ref, Result} -> Parent ! {Ref, Result};
            {'DOWN', ParentMonitor, process, Parent, _} -> exit(Worker, kill);
            {'DOWN', WorkerMonitor, process, Worker, _} -> Parent ! {Ref, {error, callback_failed}}
        after Timeout -> exit(Worker, kill), Parent ! {Ref, {error, callback_timeout}}
        end
    end),
    receive
        {Ref, Result} -> demonitor(Monitor, [flush]), Result;
        {'DOWN', Monitor, process, Guardian, _} -> {error, callback_failed}
    end.

with_envelope(H, E, Fun) ->
    case binding(E) of
        {ok, Digest} -> with_handle(H, fun(Table) -> Fun(Table, operation_key(E), Digest) end);
        Error -> Error
    end.

with_handle({?MODULE, Pool, Namespace}, Fun) when is_map(Pool), is_binary(Namespace) ->
    loom_pg_host_tx:run(Pool, fun(Tx) ->
        Table = {Tx, Namespace}, _ = config(Table), Fun(Table)
    end);
with_handle(_, _) -> {error, invalid_handle}.
operation_key(E) -> encode(maps:with([instance_id, scope, operation_id], E)).

binding(E) ->
    case loom_protocol:digest(operation, E) of
        {ok, Digest} ->
            {ok, InputDigest} = loom_protocol:digest(payload, #{schema_version => 1, value => maps:get(input, E)}),
            case {maps:get(effect, E), maps:get(input_digest, E) =:= InputDigest, byte_size(term_to_binary(E)) =< 65536} of
                {idempotent_mutation, true, true} -> {ok, Digest};
                {_, false, _} -> {error, invalid_input_digest};
                {_, _, false} -> {error, envelope_too_large};
                _ -> {error, unsupported_effect}
            end;
        _ -> {error, invalid_envelope}
    end.

existing(Table, Key, Digest) -> case read(Table, Key) of
    missing -> abort(not_found);
    #{binding := Digest} = R -> R;
    _ -> abort(binding_conflict)
end.

read(Table = {Tx, Namespace}, Key) ->
    C = config(Table),
    case q(Tx, "SELECT operation_key,binding,state,next_due_at_ms,claim_expires_at_ms,codec_version,payload "
            "FROM loom.outbox WHERE namespace=$1 AND operation_key=$2", [Namespace, Key]) of
        {ok, _, []} -> missing;
        {ok, _, [Row]} -> decode_row(Row, C);
        _ -> abort(incompatible_record)
    end.
decode_row({Key, Digest, State, Due, Expires, 1, Bytes}, C) ->
    case loom_pg_codec:decode(Bytes) of
        {ok, #{binding := Digest, envelope := E} = R} ->
            validate_record(R),
            case {operation_key(E), atom_to_binary(maps:get(state, R)), projection(R, C)} of
                {Key, State, {Due, Expires}} -> R;
                _ -> abort(incompatible_record)
            end;
        _ -> abort(incompatible_record)
    end;
decode_row(_, _) -> abort(incompatible_record).

validate_record(#{version := 1, binding := Digest, envelope := E, destination := D, intent := I,
        state := S, attempts := A, fence_attempts := F, claim_epoch := Epoch, next_attempt_unix_ms := Due,
        lease := Lease, result := Result, last_error := Error} = R)
        when (I =:= deliver orelse I =:= fence), (S =:= pending orelse S =:= uncertain orelse S =:= settled),
             is_integer(A), A >= 0, A =< 32, is_integer(F), F >= 0, F =< 32, is_integer(Due), Due >= 0,
             is_integer(Epoch), Epoch >= 0, Epoch =:= A + F,
             is_binary(D), byte_size(D) > 0, byte_size(D) =< 256, is_atom(Error), map_size(R) =:= 13 ->
    ValidEvidence = case {S, Result} of
        {pending, undefined} -> A =:= 0 andalso F =:= 0 andalso I =:= deliver andalso Lease =:= undefined;
        {uncertain, undefined} -> true;
        {uncertain, #{outcome := running}} -> valid_result(E, Result);
        {settled, #{outcome := O}} when O =:= completed; O =:= cancelled ->
            Lease =:= undefined andalso valid_result(E, Result);
        _ -> false
    end,
    case ValidEvidence andalso valid_lease(Lease, I, Epoch) andalso binding(E) =:= {ok, Digest}
            andalso unicode:characters_to_binary(D, utf8, utf8) =:= D of
        true -> ok; false -> abort(incompatible_record)
    end;
validate_record(_) -> abort(incompatible_record).

valid_lease(undefined, _, _) -> true;
valid_lease(#{token := Token, epoch := Epoch, action := Action, until_unix_ms := Until} = L, Intent, Epoch)
        when is_binary(Token), byte_size(Token) =:= 16, is_integer(Until), Until > 0, map_size(L) =:= 4 ->
    (Intent =:= fence andalso Action =:= fence) orelse
        (Intent =:= deliver andalso (Action =:= deliver orelse Action =:= inspect));
valid_lease(_, _, _) -> false.

config({Tx, Namespace}) ->
    case q(Tx, "SELECT capacity,retained_count,codec_version,payload FROM loom.outbox_namespaces "
            "WHERE namespace=$1 FOR UPDATE", [Namespace]) of
        {ok, _, [{Limit, Count, 1, Bytes}]} when Count >= 0, Count =< Limit ->
            case loom_pg_codec:decode(Bytes) of
                {ok, #{limit := Limit} = C} ->
                    case valid_config(C) of true -> C; false -> abort(incompatible_namespace) end;
                _ -> abort(incompatible_namespace)
            end;
        _ -> abort(incompatible_namespace)
    end.

reserve({Tx, Namespace}) ->
    case q(Tx, "UPDATE loom.outbox_namespaces SET retained_count=retained_count+1 "
            "WHERE namespace=$1 AND retained_count<capacity RETURNING retained_count", [Namespace]) of
        {ok, 1, _, [_]} -> ok;
        {ok, 0, _, []} -> abort(capacity_exhausted);
        _ -> abort(incompatible_namespace)
    end.

projection(R, C) ->
    Expires = case maps:get(lease, R) of undefined -> null; #{until_unix_ms := T} -> T end,
    Due = case maps:get(state, R) =:= settled orelse maps:get(counter(R), R) >= maps:get(max_attempts, C) of
        true -> null;
        false -> max(maps:get(next_attempt_unix_ms, R), case Expires of null -> 0; _ -> Expires end)
    end,
    {Due, Expires}.

snapshot(R) ->
    Until = case maps:get(lease, R) of undefined -> 0; #{until_unix_ms := Value} -> Value end,
    (maps:without([version, binding, lease, claim_epoch], R))#{claim_expires_unix_ms => Until}.
save(Table = {Tx, Namespace}, Key, R) ->
    validate_record(R), C = config(Table), {Due, Expires} = projection(R, C),
    q(Tx, "INSERT INTO loom.outbox(namespace,operation_key,binding,state,next_due_at_ms,claim_expires_at_ms,payload) "
        "VALUES($1,$2,$3,$4,$5,$6,$7) ON CONFLICT(namespace,operation_key) DO UPDATE SET "
        "state=EXCLUDED.state,next_due_at_ms=EXCLUDED.next_due_at_ms,claim_expires_at_ms=EXCLUDED.claim_expires_at_ms,payload=EXCLUDED.payload",
        [Namespace, Key, maps:get(binding, R), atom_to_binary(maps:get(state, R)), Due, Expires, encode(R)]), ok.
encode(Value) -> case loom_pg_codec:encode(Value) of {ok, Bytes} -> Bytes; _ -> abort(invalid_record) end.
q(Tx, SQL, Params) -> loom_pg_host_tx:query(Tx, SQL, Params).
now_ms() -> loom_clock:now_ms().
abort(Code) -> loom_pg_host_tx:abort(Code).
