%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Event batching for event triggers. A trigger with `batch` collects matching
%% events (per value of an optional payload `key` path) and starts one run for the
%% batch when it holds `max_size` events or `timeout_ms` after its first event,
%% whichever comes first. The run input is
%% `#{events => [#{id, type, payload}], trigger_id, params, batch => #{key, size}}`.
%%
%% A batch is sealed (written with its submission command) in one transaction and
%% submitted after it, because submission runs host authorization; a sealed batch
%% that was not submitted (a crash in between) is submitted by the next tick. Its
%% command ID derives from the trigger, key, first event and opening time, so the
%% submission is idempotent. A batch holds at most 256 KiB of events; a fuller batch is sealed
%% early.
%%
%% A trigger remembers every event it took for at least 7 days (webhook providers
%% redeliver for up to about 3): one record per event with its payload digest, its
%% batch's command ID and, once the batch is submitted, the run it started. So a
%% redelivery adds nothing and answers with that run (or `batched` while the batch
%% is open), and the same ID with another payload is an `idempotency_conflict`.
%% Records are listed in hourly chunks of at most 256 IDs per trigger; the
%% once-a-second flush deletes the chunks (and their records) older than the window,
%% a bounded amount per tick, so a publish reads and writes a constant amount.
-module(loom_event_batch).
-include_lib("loom_store/include/loom_store.hrl").
-export([add/5, flush_due/2]).
-export_type([due/0]).

-type due() :: none | integer().

-define(MAX_OPEN, 1024).
-define(MAX_BYTES, 262144).
-define(INDEX, event_batch_index).
-define(HOURS, event_batch_hours).
-define(HOUR_MS, 3600000).
-define(KEEP_HOURS, 168).
-define(CHUNK, 256).
-define(SWEEP_CHUNKS, 8).

%% Add a published event to the trigger's batch. Returns the publish reply entry.
add(Registry, Options, Scope, #{trigger_id := Id, batch := B} = T, #{event_id := EventId, type := Type, payload := Payload}) ->
    Store = loom_services:store(Options), Now = loom_clock:now_ms(),
    Key = case maps:find(key, B) of
        {ok, Path} -> case loom_condition:lookup(Path, Payload) of missing -> null; V -> V end;
        error -> null
    end,
    BatchId = {event_batch, Scope, Id, digest(Key)},
    Event = #{<<"id">> => EventId, <<"type">> => Type, <<"payload">> => Payload},
    Size = iolist_size(json:encode(Event)),
    Digest = digest({Type, Payload}),
    Result = loom_store:transaction(Store, fun() ->
        migrate(Store, Now, Scope, Id),
        Index = get(Store, ?INDEX, #{open => [], sealed => []}),
        case {get(Store, event_key(Scope, Id, EventId), none), lists:member(BatchId, maps:get(open, Index))} of
            {#{digest := D} = Seen, _} when D =:= Digest; D =:= legacy -> {duplicate, Seen};
            {#{}, _} -> {error, idempotency_conflict};
            {none, Open} when not Open, length(map_get(open, Index)) >= ?MAX_OPEN -> {error, event_batch_limit_reached};
            {none, _} ->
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
                [#{<<"id">> := First} | _] = maps:get(events, Next),
                remember(Store, Now, Scope, Id, EventId, #{version => 1, digest => Digest,
                    command_id => command_id(Options, Next, First), outcome => none}),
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
        {duplicate, Entry} -> (duplicate(Id, Entry))#{duplicate => true};
        {Outcome, Sealed} ->
            Submitted = [submit(Registry, Options, S) || S <- Sealed],
            case {Outcome, lists:last([none | Submitted])} of
                %% The once-a-second flush submitted this batch first: its outcome
                %% was recorded when it forgot the batch.
                {full, gone} -> (duplicate(Id, get(Store, event_key(Scope, Id, EventId), none)))
                    #{batch_size => maps:get(max_size, B)};
                {full, {Reply, Count}} -> (reply(Id, Reply))#{batch_size => Count};
                {{open, N}, _} ->
                    %% A new batch: have the instance seal it when its timeout passes.
                    N =:= 1 andalso due(Registry, Now + maps:get(timeout_ms, B)),
                    #{trigger_id => Id, status => batched, workflow_id => null, batch_size => N}
            end
    end.

%% Called once a second, and when a batch is due: seal batches whose timeout
%% passed and submit every sealed batch that is not submitted yet. Returns when
%% the next open batch is due, or none.
-spec flush_due(term(), map()) -> due().
flush_due(Registry, Options) ->
    Store = loom_services:store(Options), Now = loom_clock:now_ms(),
    {Sealed, Next} = loom_store:transaction(Store, fun() ->
        Index = get(Store, ?INDEX, #{open => [], sealed => []}),
        Open = [{B, get(Store, B, undefined)} || B <- maps:get(open, Index)],
        Due = [B || {B, Batch} <- Open, due_at(Batch) =< Now],
        [seal(Store, Options, B, Batch) || {B, Batch} <- Open, Batch =/= undefined, lists:member(B, Due)],
        index(Store, fun(I) -> I#{open => maps:get(open, I) -- Due} end),
        %% Numbers sort before atoms: the earliest due time, or none.
        {maps:get(sealed, get(Store, ?INDEX, #{open => [], sealed => []})),
            lists:min([none | [due_at(Batch) || {B, Batch} <- Open, not lists:member(B, Due)]])}
    end),
    [submit(Registry, Options, S) || S <- Sealed],
    sweep(Store, Now div ?HOUR_MS - ?KEEP_HOURS, ?SWEEP_CHUNKS),
    Next.

due_at(#{opened_at_unix_ms := At, timeout_ms := Timeout}) -> At + Timeout;
due_at(undefined) -> 0.

%% Tell the instance's release loop a batch is due at At.
due(Registry, At) ->
    try gen_server:cast(loom_services:resolve({loom_service, Registry, loom_instance_recovery}), {batch_due, At})
    catch _:_ -> ok end.

%% Replace the open batch with a sealed submission. In a transaction.
seal(Store, Options, BatchId, #{trigger_id := Id, events := Events} = Batch) ->
    [#{<<"id">> := First} | _] = Events,
    CommandId = command_id(Options, Batch, First),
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

%% Submit a sealed batch as its trigger's owner; forget it once Loom answered,
%% recording the answer against its events. Returns the reply and the batch size,
%% or `gone` when another submission already forgot it.
submit(Registry, Options, {event_batch_sealed, CommandId} = SealedId) ->
    Store = loom_services:store(Options),
    case get(Store, SealedId, undefined) of
        #{owner := Owner, command := Command, size := Count} ->
            Reply = loom_control:submit_scheduled(Registry, Options, Owner, Command),
            loom_store:transaction(Store, fun() ->
                answered(Store, maps:get(scope, Owner), Command, CommandId, outcome(Reply)),
                ok = loom_store:delete(Store, capacity_controls, SealedId),
                index(Store, fun(I) -> I#{sealed => lists:delete(SealedId, maps:get(sealed, I))} end)
            end),
            {Reply, Count};
        undefined -> gone
    end.

%% Record the run (or rejection) a batch's submission got against its events. The
%% trigger lives in its owner's scope.
answered(Store, Scope, #{input := #{<<"trigger_id">> := Id, <<"events">> := Events}}, CommandId, Outcome) ->
    [put(Store, K, E#{outcome => Outcome}) || #{<<"id">> := EventId} <- Events,
        K <- [event_key(Scope, Id, EventId)], #{command_id := C} = E <- [get(Store, K, none)], C =:= CommandId],
    ok.

outcome({ok, #{workflow_id := Run}}) -> {accepted, Run};
outcome({error, #{code := Code}}) -> {rejected, Code}.

%% The answer for an event the trigger already took: its batch's run once the
%% batch was submitted, else still batched.
duplicate(Id, #{outcome := {accepted, Run}}) -> #{trigger_id => Id, status => accepted, workflow_id => Run};
duplicate(Id, #{outcome := {rejected, Code}}) -> #{trigger_id => Id, status => rejected, reason => Code, workflow_id => null};
duplicate(Id, _) -> #{trigger_id => Id, status => batched, workflow_id => null}.

event_key(Scope, Id, EventId) -> {event_batch_event, Scope, Id, EventId}.

%% Write an event's record and list it in this hour's chunk. In a transaction.
remember(Store, Now, Scope, Id, EventId, Record) ->
    put(Store, event_key(Scope, Id, EventId), Record),
    Hour = Now div ?HOUR_MS, Head = {event_batch_head, Scope, Id, Hour},
    N = case get(Store, Head, undefined) of
        #{chunks := C} -> C;
        undefined ->
            Triggers = get(Store, {event_batch_hour, Hour}, #{triggers => []}),
            put(Store, {event_batch_hour, Hour}, #{triggers => lists:usort([{Scope, Id} | maps:get(triggers, Triggers)])}),
            Hours = get(Store, ?HOURS, #{hours => []}),
            put(Store, ?HOURS, #{hours => lists:usort([Hour | maps:get(hours, Hours)])}),
            put(Store, Head, #{chunks => 1}),
            1
    end,
    #{ids := Ids} = get(Store, chunk_key(Scope, Id, Hour, N), #{ids => []}),
    case length(Ids) < ?CHUNK of
        true -> put(Store, chunk_key(Scope, Id, Hour, N), #{ids => [EventId | Ids]});
        false ->
            put(Store, Head, #{chunks => N + 1}),
            put(Store, chunk_key(Scope, Id, Hour, N + 1), #{ids => [EventId]})
    end.

chunk_key(Scope, Id, Hour, N) -> {event_batch_chunk, Scope, Id, Hour, N}.

%% Versions before per-event records kept the last 1000 event IDs a trigger took
%% in one list. Carry them over once (their payload and run are unknown).
migrate(Store, Now, Scope, Id) ->
    case get(Store, {event_batch_seen, Scope, Id}, undefined) of
        #{ids := Ids} ->
            [remember(Store, Now, Scope, Id, EventId, #{version => 1, digest => legacy, command_id => null, outcome => none})
             || EventId <- lists:reverse(Ids), is_binary(EventId), get(Store, event_key(Scope, Id, EventId), none) =:= none],
            ok = loom_store:delete(Store, capacity_controls, {event_batch_seen, Scope, Id});
        _ -> ok
    end.

%% Forget the events of hours before Before: one chunk per transaction, at most
%% Budget chunks per call.
%% A plain read first, so a tick with nothing to forget writes nothing.
sweep(_, _, 0) -> ok;
sweep(Store, Before, Budget) ->
    #{hours := Hours} = get(Store, ?HOURS, #{hours => []}),
    case Hours =/= [] andalso hd(Hours) < Before andalso
            loom_store:transaction(Store, fun() -> sweep_chunk(Store, Before) end) of
        more -> sweep(Store, Before, Budget - 1);
        _ -> ok
    end.

sweep_chunk(Store, Before) ->
    #{hours := Hours} = get(Store, ?HOURS, #{hours => []}),
    case [H || H <- Hours, H < Before] of
        [] -> done;
        [Hour | _] ->
            case get(Store, {event_batch_hour, Hour}, #{triggers => []}) of
                #{triggers := []} ->
                    ok = loom_store:delete(Store, capacity_controls, {event_batch_hour, Hour}),
                    put(Store, ?HOURS, #{hours => lists:delete(Hour, Hours)});
                #{triggers := [{Scope, Id} = T | Rest]} ->
                    Head = {event_batch_head, Scope, Id, Hour},
                    case get(Store, Head, #{chunks => 0}) of
                        #{chunks := 0} ->
                            ok = loom_store:delete(Store, capacity_controls, Head),
                            put(Store, {event_batch_hour, Hour}, #{triggers => Rest -- [T]});
                        #{chunks := N} ->
                            Chunk = chunk_key(Scope, Id, Hour, N),
                            #{ids := Ids} = get(Store, Chunk, #{ids => []}),
                            [ok = loom_store:delete(Store, capacity_controls, event_key(Scope, Id, E)) || E <- Ids],
                            ok = loom_store:delete(Store, capacity_controls, Chunk),
                            put(Store, Head, #{chunks => N - 1})
                    end
            end,
            more
    end.

%% A batch's submission identity: its trigger, key, first event and opening time,
%% so a batch that an event opens again after the trigger forgot it is a new run.
command_id(Options, #{scope := Scope, trigger_id := Id, key := Key, opened_at_unix_ms := At}, First) ->
    <<"evb-", (binary:encode_hex(crypto:hash(sha256, term_to_binary(
        {maps:get(instance_id, Options), Scope, Id, Key, First, At}, [deterministic])), lowercase))/binary>>.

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
