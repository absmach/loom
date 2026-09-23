%% PostgreSQL host-owned effect receipts. Business SQL uses the callback context;
%% transport/process/file effects cannot be made atomic by this helper.
-module(loom_effects_pg).
-export([open/3, accept/2, complete/3, cancel/2, fence/2, inspect/2, query/3]).

open(Pool, Namespace, Limit) when is_map(Pool), is_binary(Namespace),
        byte_size(Namespace) > 0, byte_size(Namespace) =< 256,
        is_integer(Limit), Limit > 0, Limit =< 1000000 ->
    case loom_pg_host_tx:run(Pool, fun(Tx) ->
        query(Tx, "INSERT INTO loom.effect_namespaces(namespace,capacity,retained_count) "
            "VALUES($1,$2,0) ON CONFLICT DO NOTHING", [Namespace, Limit]),
        case query(Tx, "SELECT capacity FROM loom.effect_namespaces WHERE namespace=$1 FOR UPDATE", [Namespace]) of
            {ok, _, [{Limit}]} -> {?MODULE, Pool, Namespace};
            _ -> abort(incompatible_namespace)
        end
    end) of
        {ok, H} -> {ok, H}; Error -> Error
    end;
open(_, _, _) -> {error, invalid_options}.

accept(H, E) -> perform(H, E, accept).
complete(H, E, Fun) when is_function(Fun, 1) -> perform(H, E, {complete, Fun});
complete(_, _, _) -> {error, invalid_callback}.
cancel(H, E) -> perform(H, E, cancel).
fence(H, E) -> perform(H, E, fence).
inspect(H, E) -> perform(H, E, inspect).
query(Tx, SQL, Params) -> loom_pg_host_tx:query(Tx, SQL, Params).

perform({?MODULE, Pool, Namespace}, Envelope, Action) ->
    case binding(Envelope) of
        {ok, Digest} ->
            Receipt = <<"effect-", (binary:encode_hex(crypto:strong_rand_bytes(16), lowercase))/binary>>,
            loom_pg_host_tx:run(Pool, fun(Tx) ->
                %% Serialize admission and settlement within this bounded namespace.
                %% READ COMMITTED sees the preceding holder's committed receipt.
                case query(Tx, "SELECT capacity FROM loom.effect_namespaces WHERE namespace=$1 FOR UPDATE", [Namespace]) of
                    {ok, _, [_]} -> ok; _ -> abort(incompatible_namespace)
                end,
                Table = {Tx, Namespace},
                Key = encode(maps:with([instance_id, scope, operation_id], Envelope)),
                case query(Tx, "SELECT binding,state,codec_version,payload FROM loom.effects "
                        "WHERE namespace=$1 AND operation_key=$2", [Namespace, Key]) of
                    {ok, _, []} when Action =:= accept; Action =:= fence ->
                        Outcome = case Action of accept -> deadline(Envelope), running; fence -> cancelled end,
                        reserve(Table),
                        Result = result(Envelope, Outcome, 0, Receipt),
                        save(Table, Key, Digest, Result), Result;
                    {ok, _, []} -> abort(not_found);
                    {ok, _, [{Digest, State, 1, Bytes}]} ->
                        case loom_pg_codec:decode(Bytes) of
                            {ok, #{outcome := Outcome} = Result} ->
                                case {loom_protocol:validate_result(Envelope, Result),
                                        maps:is_key(receipt_ref, Result), atom_to_binary(Outcome) =:= State} of
                                    {{ok, _}, true, true} -> settle(Action, Table, Key, Digest, Envelope, Result, Receipt);
                                    _ -> abort(invalid_evidence)
                                end;
                            _ -> abort(invalid_evidence)
                        end;
                    {ok, _, [{Other, _, 1, _}]} when Other =/= Digest -> abort(binding_conflict);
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
    Output = Fun(element(1, Table)),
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

reserve({Tx, Namespace}) ->
    case query(Tx, "UPDATE loom.effect_namespaces SET retained_count=retained_count+1 "
            "WHERE namespace=$1 AND retained_count<capacity RETURNING retained_count", [Namespace]) of
        {ok, 1, _, [_]} -> ok;
        {ok, 0, _, []} -> abort(capacity_exhausted);
        _ -> abort(incompatible_namespace)
    end.
save({Tx, Namespace}, Key, Digest, Result) ->
    query(Tx, "INSERT INTO loom.effects(namespace,operation_key,binding,state,payload) VALUES($1,$2,$3,$4,$5) "
        "ON CONFLICT(namespace,operation_key) DO UPDATE SET state=EXCLUDED.state,payload=EXCLUDED.payload",
        [Namespace, Key, Digest, atom_to_binary(maps:get(outcome, Result)), encode(Result)]), ok.
encode(Value) ->
    case loom_pg_codec:encode(Value) of {ok, Bytes} -> Bytes; _ -> abort(invalid_output) end.
abort(Code) -> loom_pg_host_tx:abort(Code).

result(Envelope, Outcome, Output, Receipt) ->
    (maps:with([schema_version, instance_id, scope, workflow_id, task_id, attempt_id,
        operation_id, generation, input_digest], Envelope))#{outcome => Outcome, output => Output, receipt_ref => Receipt}.

deadline(#{deadline_unix_ms := Deadline}) ->
    case erlang:system_time(millisecond) < Deadline of true -> ok; false -> abort(deadline_exceeded) end.
