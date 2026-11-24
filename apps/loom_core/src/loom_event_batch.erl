%% Event batching for event triggers. A trigger with `batch` collects matching
%% events (per value of an optional payload `key` path) and starts one run for the
%% batch when it holds `max_size` events or `timeout_ms` after its first event,
%% whichever comes first. The run input is
%% `#{events => [#{id, type, payload}], trigger_id, params, batch => #{key, size}}`.
%%
%% A batch is sealed (written with its submission command) in one transaction and
%% submitted after it, because submission runs host authorization; a sealed batch
%% that was not submitted (a crash in between) is submitted by the next tick. Its
%% command ID derives from the trigger, key and first event, so the submission is
%% idempotent. An event ID a trigger already batched is not batched again. A batch
%% holds at most 256 KiB of events; a fuller batch is sealed early.
-module(loom_event_batch).
-include_lib("loom_store/include/loom_store.hrl").
-export([add/5, flush_due/2]).

-define(MAX_OPEN, 1024).
-define(MAX_BYTES, 262144).
-define(SEEN, 1000).
-define(INDEX, event_batch_index).

%% Add a published event to the trigger's batch. Returns the publish reply entry.
add(Registry, Options, Scope, #{trigger_id := Id, batch := B} = T, #{event_id := EventId, type := Type, payload := Payload}) ->
    Store = loom_services:store(Options), Now = erlang:system_time(millisecond),
    Key = case maps:find(key, B) of
        {ok, Path} -> case loom_condition:lookup(Path, Payload) of missing -> null; V -> V end;
        error -> null
    end,
    BatchId = {event_batch, Scope, Id, digest(Key)},
    Event = #{<<"id">> => EventId, <<"type">> => Type, <<"payload">> => Payload},
    Size = iolist_size(json:encode(Event)),
    Result = loom_store:transaction(Store, fun() ->
        Seen = get(Store, {event_batch_seen, Scope, Id}, #{ids => []}),
        Index = get(Store, ?INDEX, #{open => [], sealed => []}),
        case {lists:member(EventId, maps:get(ids, Seen)), lists:member(BatchId, maps:get(open, Index))} of
            {true, _} -> {duplicate, []};
            {false, Open} when not Open, length(map_get(open, Index)) >= ?MAX_OPEN -> {error, event_batch_limit_reached};
            {false, _} ->
                put(Store, {event_batch_seen, Scope, Id},
                    #{ids => lists:sublist([EventId | maps:get(ids, Seen)], ?SEEN)}),
                Current = get(Store, BatchId, undefined),
                %% Seal a batch this event would push past the byte bound first.
                {Sealed0, Base} = case Current of
                    #{bytes := Bytes} when Bytes + Size > ?MAX_BYTES -> {[seal(Store, Options, BatchId, Current)], undefined};
                    _ -> {[], Current}
                end,
                Batch = case Base of
                    undefined -> #{version => 1, scope => Scope, trigger_id => Id, key => Key, owner => maps:get(context, T),
                        definition => maps:get(definition, T), params => maps:get(input, T),
                        max_size => maps:get(max_size, B), timeout_ms => maps:get(timeout_ms, B),
                        opened_at_unix_ms => Now, events => [], bytes => 0};
                    _ -> Base
                end,
                Next = Batch#{events => maps:get(events, Batch) ++ [Event], bytes => maps:get(bytes, Batch) + Size},
                case length(maps:get(events, Next)) >= maps:get(max_size, Next) of
                    true -> {full, Sealed0 ++ [seal(Store, Options, BatchId, Next)]};
                    false ->
                        put(Store, BatchId, Next),
                        index(Store, fun(I) -> I#{open => lists:usort([BatchId | maps:get(open, I)])} end),
                        {{open, length(maps:get(events, Next))}, Sealed0}
                end
        end
    end),
    case Result of
        {error, Code} -> #{trigger_id => Id, status => rejected, reason => Code, workflow_id => null};
        {Outcome, Sealed} ->
            Submitted = [submit(Registry, Options, S) || S <- Sealed],
            case {Outcome, lists:last([none | Submitted])} of
                {full, {Reply, Count}} -> (reply(Id, Reply))#{batch_size => Count};
                {{open, N}, _} -> #{trigger_id => Id, status => batched, workflow_id => null, batch_size => N};
                {duplicate, _} -> #{trigger_id => Id, status => batched, workflow_id => null, duplicate => true}
            end
    end.

%% Called once a second: seal batches whose timeout passed and submit every sealed
%% batch that is not submitted yet.
flush_due(Registry, Options) ->
    Store = loom_services:store(Options), Now = erlang:system_time(millisecond),
    Sealed = loom_store:transaction(Store, fun() ->
        Index = get(Store, ?INDEX, #{open => [], sealed => []}),
        Due = [B || B <- maps:get(open, Index),
            case get(Store, B, undefined) of
                #{opened_at_unix_ms := At, timeout_ms := Timeout} -> At + Timeout =< Now;
                undefined -> true
            end],
        [seal(Store, Options, B, Batch) || B <- Due, Batch <- [get(Store, B, undefined)], Batch =/= undefined],
        index(Store, fun(I) -> I#{open => maps:get(open, I) -- Due} end),
        maps:get(sealed, get(Store, ?INDEX, #{open => [], sealed => []}))
    end),
    [submit(Registry, Options, S) || S <- Sealed],
    ok.

%% Replace the open batch with a sealed submission. In a transaction.
seal(Store, Options, BatchId, #{scope := Scope, trigger_id := Id, events := Events} = Batch) ->
    [#{<<"id">> := First} | _] = Events,
    CommandId = <<"evb-", (binary:encode_hex(crypto:hash(sha256, term_to_binary(
        {maps:get(instance_id, Options), Scope, Id, maps:get(key, Batch), First}, [deterministic])), lowercase))/binary>>,
    SealedId = {event_batch_sealed, CommandId},
    Command = #{schema_version => 1, command_id => CommandId, host_run_id => CommandId,
        definition => maps:get(definition, Batch),
        input => #{<<"events">> => Events, <<"trigger_id">> => Id, <<"params">> => maps:get(params, Batch),
            <<"batch">> => #{<<"key">> => maps:get(key, Batch), <<"size">> => length(Events)}}},
    put(Store, SealedId, #{version => 1, owner => maps:get(owner, Batch), command => Command, size => length(Events)}),
    ok = loom_store:delete(Store, capacity_controls, BatchId),
    index(Store, fun(I) -> I#{open => lists:delete(BatchId, maps:get(open, I)),
        sealed => lists:usort([SealedId | maps:get(sealed, I)])} end),
    SealedId.

%% Submit a sealed batch as its trigger's owner; forget it once Loom answered.
%% Returns the reply and the batch size.
submit(Registry, Options, SealedId) ->
    Store = loom_services:store(Options),
    case get(Store, SealedId, undefined) of
        #{owner := Owner, command := Command, size := Count} ->
            Reply = loom_control:submit_scheduled(Registry, Options, Owner, Command),
            loom_store:transaction(Store, fun() ->
                ok = loom_store:delete(Store, capacity_controls, SealedId),
                index(Store, fun(I) -> I#{sealed => lists:delete(SealedId, maps:get(sealed, I))} end)
            end),
            {Reply, Count};
        undefined -> {{error, #{code => not_found}}, 0}
    end.

reply(Id, {ok, #{workflow_id := Run}}) -> #{trigger_id => Id, status => accepted, workflow_id => Run};
reply(Id, {error, #{code := Code}}) -> #{trigger_id => Id, status => rejected, reason => Code, workflow_id => null}.

digest(Key) -> crypto:hash(sha256, term_to_binary(Key, [deterministic])).

index(Store, Fun) -> put(Store, ?INDEX, Fun(get(Store, ?INDEX, #{open => [], sealed => []}))).

get(Store, Id, Default) ->
    case loom_store:get(Store, capacity_controls, Id) of
        {ok, #capacity_control{data = D}} -> D;
        _ -> Default
    end.

put(Store, Id, Data) -> ok = loom_store:put(Store, capacity_controls, #capacity_control{id = Id, data = Data}).
