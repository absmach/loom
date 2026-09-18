%% Opt-in HOST effect boundary, not private workflow storage. The host chooses a
%% dedicated disc_copies table. Only transactional Mnesia mutations belong in Fun;
%% network/files/process effects cannot be made atomic by this helper.
-module(loom_effects_mnesia).
-export([open/2, accept/2, complete/3, cancel/2, fence/2, inspect/2]).

-define(RECORD, loom_host_effect).
-define(META, '$loom_host_effect_schema').

open(Table, Limit) when is_atom(Table), is_integer(Limit), Limit > 0, Limit =< 1000000 ->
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
                case transaction(fun() ->
                    mnesia:write_lock_table(Table),
                    case mnesia:read(Table, ?META, write) of
                        [] ->
                            case mnesia:first(Table) of
                                '$end_of_table' ->
                                    mnesia:write(Table, {?RECORD, ?META, #{version => 1, limit => Limit, count => 0}}, write);
                                _ -> abort(incompatible_table)
                            end;
                        [{?RECORD, ?META, #{version := 1, limit := Limit, count := Count}}]
                                when is_integer(Count), Count >= 0, Count =< Limit -> ok;
                        _ -> abort(incompatible_table)
                    end,
                    {?MODULE, Table}
                end) of
                    {ok, Handle} -> {ok, Handle};
                    Error -> Error
                end
            catch
                throw:Code -> {error, Code};
                _:_ -> {error, unavailable}
            end
    end;
open(_, _) -> {error, invalid_options}.

accept(Handle, Envelope) -> perform(Handle, Envelope, accept).
complete(Handle, Envelope, Fun) when is_function(Fun, 0) -> perform(Handle, Envelope, {complete, Fun});
complete(_, _, _) -> {error, invalid_callback}.
cancel(Handle, Envelope) -> perform(Handle, Envelope, cancel).
%% Unlike cancel/2, persist a tombstone even when delivery has not arrived yet.
fence(Handle, Envelope) -> perform(Handle, Envelope, fence).
inspect(Handle, Envelope) -> perform(Handle, Envelope, inspect).

perform({?MODULE, Table}, Envelope, Action) when is_atom(Table) ->
    case binding(Envelope) of
        {ok, Digest} ->
            %% Stable across transaction retries. Receipt IDs are references, not
            %% authority: the host must compare results with this durable record.
            Receipt = <<"effect-", (binary:encode_hex(crypto:strong_rand_bytes(16), lowercase))/binary>>,
            transaction(fun() ->
                Key = maps:with([instance_id, scope, operation_id], Envelope),
                case mnesia:read(Table, Key, write) of
                    [] when Action =:= accept ->
                        deadline(Envelope), reserve(Table),
                        Result = result(Envelope, running, 0, Receipt),
                        save(Table, Key, Digest, Result), Result;
                    [] when Action =:= fence ->
                        reserve(Table),
                        Result = result(Envelope, cancelled, 0, Receipt),
                        save(Table, Key, Digest, Result), Result;
                    [] -> abort(not_found);
                    [{?RECORD, Key, #{version := 1, binding := Digest, result := Result}}] ->
                        case {loom_protocol:validate_result(Envelope, Result), maps:is_key(receipt_ref, Result)} of
                            {{ok, _}, true} -> settle(Action, Table, Key, Digest, Envelope, Result, Receipt);
                            _ -> abort(invalid_evidence)
                        end;
                    [{?RECORD, Key, #{version := 1, binding := _}}] -> abort(binding_conflict);
                    _ -> abort(incompatible_record)
                end
            end);
        Error -> Error
    end;
perform(_, _, _) -> {error, invalid_handle}.

binding(Envelope) ->
    case loom_protocol:digest(operation, Envelope) of
        {ok, Digest} ->
            {ok, InputDigest} = loom_protocol:digest(payload, #{schema_version => 1, value => maps:get(input, Envelope)}),
            case InputDigest =:= maps:get(input_digest, Envelope) of
                true -> {ok, Digest}; false -> {error, invalid_input_digest}
            end;
        _ -> {error, invalid_envelope}
    end.

settle({complete, Fun}, Table, Key, Digest, Envelope, #{outcome := running}, Receipt) ->
    deadline(Envelope),
    Output = Fun(),
    Result = result(Envelope, completed, Output, Receipt),
    case loom_protocol:validate_result(Envelope, Result) of
        {ok, _} ->
            deadline(Envelope), save(Table, Key, Digest, Result), Result;
        _ -> abort(invalid_output)
    end;
settle(Action, Table, Key, Digest, Envelope, #{outcome := running}, Receipt)
        when Action =:= cancel; Action =:= fence ->
    %% The same write lock that gates completion commits the cancellation fence.
    %% No callback is needed: only mutations through complete/3 are protected.
    Result = result(Envelope, cancelled, 0, Receipt),
    save(Table, Key, Digest, Result), Result;
settle(_, _, _, _, _, #{outcome := Outcome} = Result, _)
        when Outcome =:= running; Outcome =:= completed; Outcome =:= cancelled -> Result;
settle(_, _, _, _, _, _, _) -> abort(invalid_evidence).

reserve(Table) ->
    case mnesia:read(Table, ?META, write) of
        [{?RECORD, ?META, #{version := 1, count := Count, limit := Limit} = Meta}]
                when is_integer(Count), is_integer(Limit), Count >= 0, Count < Limit ->
            mnesia:write(Table, {?RECORD, ?META, Meta#{count => Count + 1}}, write);
        [{?RECORD, ?META, #{version := 1, count := Count, limit := Limit}}]
                when is_integer(Count), Count =:= Limit -> abort(capacity_exhausted);
        _ -> abort(incompatible_table)
    end.

save(Table, Key, Digest, Result) ->
    mnesia:write(Table, {?RECORD, Key, #{version => 1, binding => Digest, result => Result}}, write).

result(Envelope, Outcome, Output, Receipt) ->
    (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id,
        operation_id, generation, input_digest], Envelope))#{outcome => Outcome, output => Output, receipt_ref => Receipt}.

deadline(#{deadline_unix_ms := Deadline}) ->
    case erlang:system_time(millisecond) < Deadline of true -> ok; false -> abort(deadline_exceeded) end.
abort(Code) -> mnesia:abort({loom_host_effect, Code}).

transaction(Fun) ->
    %% Do not acknowledge a nested transaction before the host's outer commit.
    case mnesia:is_transaction() of
        true -> {error, nested_transaction};
        false ->
            case mnesia:sync_transaction(Fun, [], 5) of
                {atomic, Value} ->
                    try mnesia:sync_log() of
                        ok -> {ok, Value}; _ -> {error, durability_unknown}
                    catch _:_ -> {error, durability_unknown} end;
                {aborted, {loom_host_effect, Code}} -> {error, Code};
                {aborted, _} -> {error, transaction_failed}
            end
    end.
