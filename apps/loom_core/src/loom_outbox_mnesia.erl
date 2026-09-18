%% Opt-in HOST sender ledger for a qualified deduplicating/fencing receiver.
%% No automatic dispatcher, network transport or workflow state changes.
-module(loom_outbox_mnesia).
-export([open/2, enqueue/3, request_cancel/2, inspect/2, pending/2, dispatch/3]).

-define(RECORD, loom_host_delivery).
-define(META, '$loom_host_outbox_schema').

open(Table, Options) when is_atom(Table), is_map(Options) ->
    Defaults = #{limit => 4096, max_attempts => 8, retry_delay_ms => 1000, timeout_ms => 5000},
    Config = maps:merge(Defaults, Options),
    case valid_config(Config) of
        false -> {error, invalid_options};
        true -> open_table(Table, Config)
    end;
open(_, _) -> {error, invalid_options}.

valid_config(#{limit := Limit, max_attempts := Attempts, retry_delay_ms := Delay,
        timeout_ms := Timeout} = C) ->
    map_size(C) =:= 4 andalso is_integer(Limit) andalso Limit >= 1 andalso Limit =< 4096
        andalso is_integer(Attempts) andalso Attempts >= 1 andalso Attempts =< 32
        andalso is_integer(Delay) andalso Delay >= 0 andalso Delay =< 60000
        andalso is_integer(Timeout) andalso Timeout >= 1 andalso Timeout =< 5000;
valid_config(_) -> false.

open_table(Table, Config) ->
    case mnesia:is_transaction() of
        true -> {error, nested_transaction};
        false ->
            try
                case mnesia:create_table(Table, [{record_name, ?RECORD}, {attributes, [key, value]},
                        {type, set}, {disc_copies, [node()]}]) of
                    {atomic, ok} -> ok;
                    {aborted, {already_exists, Table}} -> ok;
                    _ -> throw(unavailable)
                end,
                ok = mnesia:wait_for_tables([Table], 10000),
                case {mnesia:table_info(Table, record_name), mnesia:table_info(Table, attributes),
                      mnesia:table_info(Table, type), mnesia:table_info(Table, storage_type)} of
                    {?RECORD, [key, value], set, disc_copies} -> ok;
                    _ -> throw(incompatible_table)
                end,
                transaction(fun() ->
                    mnesia:write_lock_table(Table),
                    case mnesia:read(Table, ?META, write) of
                        [] ->
                            case mnesia:first(Table) of
                                '$end_of_table' -> save(Table, ?META, #{version => 1, config => Config, count => 0});
                                _ -> abort(incompatible_table)
                            end;
                        [{?RECORD, ?META, #{version := 1, config := Config, count := N}}]
                                when is_integer(N), N >= 0 ->
                            case N =< maps:get(limit, Config) of true -> ok; false -> abort(incompatible_table) end;
                        _ -> abort(incompatible_table)
                    end,
                    {?MODULE, Table}
                end)
            catch throw:Code -> {error, Code}; _:_ -> {error, unavailable} end
    end.

enqueue(H, E, Destination) when is_binary(Destination), byte_size(Destination) > 0,
        byte_size(Destination) =< 256 ->
    case unicode:characters_to_binary(Destination, utf8, utf8) of
        Destination -> with_envelope(H, E, fun(Table, Key, Digest) ->
            case read(Table, Key) of
                missing ->
                    case now_ms() < maps:get(deadline_unix_ms, E) of true -> ok; false -> abort(deadline_exceeded) end,
                    reserve(Table),
                    R = #{version => 1, binding => Digest, envelope => E, destination => Destination,
                        intent => deliver, state => pending, attempts => 0, fence_attempts => 0,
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

pending({?MODULE, Table}, Limit) when is_atom(Table), is_integer(Limit), Limit >= 1, Limit =< 100 ->
    transaction(fun() ->
        C = config(Table), Now = now_ms(),
        %% Scan at most the configured 4096 rows, retain at most Limit candidates.
        Rows = mnesia:foldl(fun
            ({?RECORD, ?META, _}, Acc) -> Acc;
            ({?RECORD, Key, R}, Acc) ->
                validate_record(R),
                case ready(R, C, Now) of
                    ok -> lists:sublist(lists:sort([{maps:get(next_attempt_unix_ms, R), Key, R} | Acc]), Limit);
                    _ -> Acc
                end
        end, [], Table),
        [snapshot(R) || {_, _, R} <- Rows]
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
            Lease = #{token => Token, action => Action, until_unix_ms => Now + maps:get(timeout_ms, C) + 1000},
            New = R#{state => uncertain, Counter => maps:get(Counter, R) + 1, lease => Lease},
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
    case maps:get(lease, R) of #{token := Token} -> ok; _ -> abort(stale_delivery) end,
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

with_envelope({?MODULE, Table}, E, Fun) when is_atom(Table) ->
    case binding(E) of
        {ok, Digest} -> transaction(fun() -> Fun(Table, maps:with([instance_id, scope, operation_id], E), Digest) end);
        Error -> Error
    end;
with_envelope(_, _, _) -> {error, invalid_handle}.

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

read(Table, Key) -> case mnesia:read(Table, Key, write) of
    [] -> missing;
    [{?RECORD, Key, R}] -> validate_record(R), R;
    _ -> abort(incompatible_record)
end.

validate_record(#{version := 1, binding := Digest, envelope := E, destination := D, intent := I,
        state := S, attempts := A, fence_attempts := F, next_attempt_unix_ms := Due,
        lease := Lease, result := Result, last_error := Error} = R)
        when (I =:= deliver orelse I =:= fence), (S =:= pending orelse S =:= uncertain orelse S =:= settled),
             is_integer(A), A >= 0, A =< 32, is_integer(F), F >= 0, F =< 32, is_integer(Due), Due >= 0,
             is_binary(D), byte_size(D) > 0, byte_size(D) =< 256, is_atom(Error), map_size(R) =:= 12 ->
    ValidEvidence = case {S, Result} of
        {pending, undefined} -> A =:= 0 andalso F =:= 0 andalso I =:= deliver andalso Lease =:= undefined;
        {uncertain, undefined} -> true;
        {uncertain, #{outcome := running}} -> valid_result(E, Result);
        {settled, #{outcome := O}} when O =:= completed; O =:= cancelled ->
            Lease =:= undefined andalso valid_result(E, Result);
        _ -> false
    end,
    case ValidEvidence andalso valid_lease(Lease, I) andalso binding(E) =:= {ok, Digest}
            andalso unicode:characters_to_binary(D, utf8, utf8) =:= D of
        true -> ok; false -> abort(incompatible_record)
    end;
validate_record(_) -> abort(incompatible_record).

valid_lease(undefined, _) -> true;
valid_lease(#{token := Token, action := Action, until_unix_ms := Until} = L, Intent)
        when is_binary(Token), byte_size(Token) =:= 16, is_integer(Until), Until > 0, map_size(L) =:= 3 ->
    (Intent =:= fence andalso Action =:= fence) orelse
        (Intent =:= deliver andalso (Action =:= deliver orelse Action =:= inspect));
valid_lease(_, _) -> false.

config(Table) ->
    case mnesia:read(Table, ?META, read) of
        [{?RECORD, ?META, #{version := 1, config := C}}] ->
            case valid_config(C) of true -> C; false -> abort(incompatible_table) end;
        _ -> abort(incompatible_table)
    end.

reserve(Table) ->
    C = config(Table),
    [{?RECORD, ?META, Meta = #{count := Count}}] = mnesia:read(Table, ?META, write),
    case is_integer(Count) andalso Count >= 0 andalso Count < maps:get(limit, C) of
        true -> save(Table, ?META, Meta#{count => Count + 1});
        false -> abort(capacity_exhausted)
    end.

snapshot(R) ->
    Until = case maps:get(lease, R) of undefined -> 0; #{until_unix_ms := Value} -> Value end,
    (maps:without([version, binding, lease], R))#{claim_expires_unix_ms => Until}.
save(Table, Key, Value) -> mnesia:write(Table, {?RECORD, Key, Value}, write).
now_ms() -> erlang:system_time(millisecond).
abort(Code) -> mnesia:abort({loom_host_outbox, Code}).

transaction(Fun) ->
    case mnesia:is_transaction() of
        true -> {error, nested_transaction};
        false ->
            case mnesia:sync_transaction(Fun, [], 5) of
                {atomic, Value} ->
                    try mnesia:sync_log() of ok -> {ok, Value}; _ -> {error, durability_unknown}
                    catch _:_ -> {error, durability_unknown} end;
                {aborted, {loom_host_outbox, Code}} -> {error, Code};
                {aborted, _} -> {error, transaction_failed}
            end
    end.
