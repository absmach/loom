%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Durable sub-step journal for journaled operations (agent step contract J1).
%%
%% Worker code wraps each model call, tool call or other effect in an entry with
%% a stable key. `begin` commits the entry's intent before the effect; `commit`
%% records its bounded result. Entries belong to the step, not the attempt, so a
%% later attempt receives `completed` (or `failed`) for recorded work and runs
%% only what is new. Asking for an existing key with a different effect or input
%% is a divergence and fails the attempt finally.
%%
%% An open entry left by a lost attempt is resolved by its effect class:
%% read_only and idempotent_mutation run again (the key is the idempotency key);
%% billable and uncertain_mutation stay unresolved, so the run suspends for
%% inspection. Only registrations declaring `journaled: true` may journal; that
%% is the host's attestation that every external effect goes through entries.
-module(loom_journal).
-include_lib("loom_store/include/loom_store.hrl").
-export([answer_signal/0, replay_spec/1]).
-export([pause_signal/0, recovery/2, any_signal/0, any_branch_for/2, any_child_finished/2]).
-export([begin_record/3, finish_begin/3]).
-export([callback/3, over/1, spawn_allowed/6, begin_entry/3, commit/3, recoverable/3, list/3, projection/1, journaled/2,
    waiting_entry/2, resolve_waiting/4, join_results/2, spawned_children/2]).
-define(MAX_DEPTH, 8).

-define(MAX_ENTRIES, 256).
-define(MAX_YIELDS, 64).
%% The longest wait, sleep or pause: a year (loom_protocol's MAX_WAIT_MS).
-define(MAX_PAUSE_MS, 31536000000).
-define(SUBMIT_TRIES, 6).
-define(MAX_VALUE_BYTES, 65536).
-define(MAX_STEP_BYTES, 1048576).
-define(EFFECTS, [read_only, billable, idempotent_mutation, uncertain_mutation]).

%% Closure injected into a journaled embedded operation's options. The journal
%% refuses a call once the attempt is over: its run stopped (the commit comes
%% before the engine ends the code) or another attempt took the step. Code that
%% went on from such a refusal would complete the step on a sleep, child or call
%% that never was, so the attempt ends at the call. `Over` (see over/1) records
%% why, for code that catches the throw or calls from another process.
callback(Options, Envelope, Over) ->
    Call = fun(Fun, Request) ->
        case atomics:get(Over, 1) of
            0 -> live(Fun(Options, Envelope, Request), Request, Over);
            _ -> throw({loom_journal_over, maps:get(key, Request, null)})
        end
    end,
    fun(#{action := begin_entry} = Request) -> Call(fun begin_entry/3, Request);
       (#{action := commit} = Request) -> Call(fun commit/3, Request);
       (_) -> err(invalid_request)
    end.

live({error, #{code := attempt_not_running}}, Request, Over) -> ended(1, Request, Over);
live({error, #{code := unavailable}}, Request, Over) -> ended(2, Request, Over);
live(Reply, _, _) -> Reply.

ended(Why, Request, Over) ->
    _ = atomics:compare_exchange(Over, 1, 0, Why),
    throw({loom_journal_over, maps:get(key, Request, null)}).

%% `stopped`: the attempt was over. `lost`: a child could not be submitted for
%% now; a replacement attempt submits it under the same identity.
over(Over) ->
    case atomics:get(Over, 1) of 0 -> false; 1 -> stopped; 2 -> lost end.

%% Kinds: `call` (an effect run by worker code), `sleep` and `wait`. A sleep or
%% wait records a pause; the worker then ends its attempt by yielding and the
%% engine resumes the step with a new attempt once it is due or signalled.
begin_entry(Options, Envelope, Request) ->
    finish_begin(Options, Envelope, begin_record(Options, Envelope, Request)).

%% A recorded spawn still needs its child submitted. That runs host
%% authorization, so callers inside a storage transaction (the remote worker
%% mailbox) record first and call finish_begin/3 after their transaction.
finish_begin(Options, Envelope, {submit, Id, Child}) -> submit(Options, Envelope, Id, Child, ?SUBMIT_TRIES);
finish_begin(_, _, Reply) -> Reply.

%% A child that could not be submitted for now is tried again: its entry is
%% recorded and its identity fixed. Nothing can be submitted once the run stopped;
%% the attempt is over then, which the caller must not take for a refusal.
submit(Options, Envelope, Id, Child, Tries) ->
    case submit_child(Options, Envelope, Id, Child) of
        {error, #{code := unavailable}} = Unavailable ->
            Store = loom_services:store(Options),
            case loom_store:read_transaction(Store, fun() -> current(Store, Options, Envelope) end) of
                {ok, _} when Tries > 1 ->
                    timer:sleep(50 bsl (?SUBMIT_TRIES - Tries)),
                    submit(Options, Envelope, Id, Child, Tries - 1);
                {ok, _} -> Unavailable;
                Over -> Over
            end;
        Reply -> Reply
    end.

%% Answer the request that completed the wait recorded under `key` (see
%% loom_request). The same response may be repeated by a later attempt.
begin_record(Options, Envelope, #{key := Key, kind := respond} = Request) ->
    Value = maps:get(input, Request, null),
    case {valid_key(Key), bounded(Value)} of
        {true, {ok, _}} ->
            Store = loom_services:store(Options),
            loom_store:transaction(Store, fun() ->
                case current(Store, Options, Envelope) of
                    {ok, _} -> respond_entry(Store, id(Envelope, Key), Value);
                    Error -> Error
                end
            end);
        {_, {error, _} = Error} -> Error;
        _ -> err(invalid_request)
    end;
%% Take `units` from a shared rate limiter (loom_rate_limit) before a call. When
%% the bucket is short, the reply is `retry` with `retry_after_ms` if that is
%% within the caller's `wait_ms` (it waits and asks again; nothing is recorded),
%% else the step yields like a sleep and asks again when it resumes. A granted
%% entry is reused by later attempts, so units are taken once per entry.
begin_record(Options, Envelope, #{key := Key, kind := rate_limit, limiter := Name} = Request) ->
    Units = maps:get(units, Request, 1), LimitKey = maps:get(limit_key, Request, null),
    Wait = maps:get(wait_ms, Request, 0),
    case valid_key(Key) andalso valid_key(Name) andalso (LimitKey =:= null orelse valid_key(LimitKey))
            andalso is_integer(Units) andalso Units >= 1 andalso Units =< 1000000000
            andalso is_integer(Wait) andalso Wait >= 0 andalso Wait =< 60000 of
        false -> err(invalid_request);
        true ->
            {ok, Digest} = digest(#{<<"limiter">> => Name, <<"key">> => LimitKey, <<"units">> => Units}),
            Store = loom_services:store(Options),
            loom_store:transaction(Store, fun() ->
                case current(Store, Options, Envelope) of
                    {ok, E} -> rate_current(Options, Store, Envelope, E, Key, Digest, {Name, LimitKey, Units}, Wait);
                    Error -> Error
                end
            end)
    end;
%% Correct the acquisition recorded under `acquired_key` by the units actually
%% used: the difference is refunded or charged, once.
begin_record(Options, Envelope, #{key := Key, kind := rate_limit_settle, acquired_key := Of, units := Used}) ->
    case valid_key(Key) andalso valid_key(Of) andalso Key =/= Of
            andalso is_integer(Used) andalso Used >= 0 andalso Used =< 1000000000 of
        false -> err(invalid_request);
        true ->
            {ok, Digest} = digest(#{<<"acquired_key">> => Of, <<"units">> => Used}),
            Store = loom_services:store(Options),
            loom_store:transaction(Store, fun() ->
                case current(Store, Options, Envelope) of
                    {ok, E} -> settle_current(Options, Store, Envelope, E, Key, Digest, Of, Used);
                    Error -> Error
                end
            end)
    end;
%% Score this run (loom_score): `name`, a number `value` and an optional
%% `comment`, recorded once under `key` and counted in the run's aggregates.
begin_record(Options, Envelope, #{key := Key, kind := score} = Request) ->
    Name = maps:get(name, Request, undefined), Value = maps:get(value, Request, undefined),
    Comment = maps:get(comment, Request, null),
    case valid_key(Key) andalso valid_key(Name) andalso is_number(Value) andalso abs(Value) =< 1.0e15
            andalso (Comment =:= null orelse is_binary(Comment) andalso byte_size(Comment) =< 1024) of
        false -> err(invalid_request);
        true ->
            {ok, Digest} = digest(#{<<"name">> => Name, <<"value">> => Value, <<"comment">> => Comment}),
            Store = loom_services:store(Options),
            Reply = loom_store:transaction(Store, fun() ->
                case current(Store, Options, Envelope) of
                    {ok, E} -> score_current(Options, Store, Envelope, E, Key, Digest, Name, Value, Comment);
                    Error -> Error
                end
            end),
            case Reply of
                {ok, R, Notes} -> loom_notify:nudge(Options, Notes), {ok, R};
                Other -> Other
            end
    end;
%% Keyed durable state (loom_memory): read, write or delete one key of a store
%% in the run's scope, applied in the commit that records the entry. A later
%% attempt gets the recorded value or result back; a failed `expected_revision`
%% is a result (`written`/`deleted` false with the current revision).
begin_record(Options, Envelope, #{key := Key, kind := Kind} = Request)
        when Kind =:= memory_get; Kind =:= memory_list; Kind =:= memory_put; Kind =:= memory_delete ->
    case {valid_key(Key), memory_input(Kind, Request)} of
        {true, {ok, Input}} ->
            case digest(Input) of
                {ok, Digest} ->
                    Store = loom_services:store(Options),
                    loom_store:transaction(Store, fun() ->
                        case current(Store, Options, Envelope) of
                            {ok, E} -> memory_current(Store, Envelope, E, Key, Kind, Digest, Request);
                            Error -> Error
                        end
                    end);
                Error -> Error
            end;
        _ -> err(invalid_request)
    end;
begin_record(Options, Envelope, #{key := Key} = Request) ->
    case maps:get(kind, Request, call) =:= call andalso fault(Options, Envelope, Key, before_call) of
        true -> loom_fault:crash(Options, loom_services:store(Options), Envelope);
        false -> begin_call(Options, Envelope, Request)
    end;
begin_record(_, _, _) -> err(invalid_request).

begin_call(Options, Envelope, #{key := Key} = Request) ->
    Breaker = maps:get(circuit_breaker, Request, none), Wait = maps:get(wait_ms, Request, 0),
    OutputSchema = case maps:get(output_schema, Request, null) of
        null -> none;
        S -> case loom_input_schema:valid(S) of ok -> S; _ -> invalid end
    end,
    Undo = case maps:get(compensate, Request, null) of
        null -> none;
        C -> case loom_saga:request(C, Options) of {ok, Given} -> Given; error -> invalid end
    end,
    Retry = retry_policy(maps:get(retry, Request, null), Wait),
    case {valid_key(Key), normalize(Request), guard(Breaker, Wait)} of
        {true, {ok, Kind, Effect, _, _}, true}
                when Retry =:= invalid; Retry =/= none, Kind =/= call; Retry =/= none, Effect =:= uncertain_mutation ->
            err(invalid_retry_policy);
        {true, {ok, Kind, _, _, _}, true} when Undo =:= invalid; Undo =/= none, Kind =/= call ->
            err(invalid_compensation);
        {true, {ok, Kind, _, _, _}, true} when OutputSchema =:= invalid; OutputSchema =/= none, Kind =/= call ->
            err(invalid_output_schema);
        {true, {ok, Kind, Effect, Input, Pause}, true} when Breaker =:= none; Kind =:= call ->
            case digest(Input) of
                {ok, Digest} ->
                    %% The deterministic child identity makes a repeated
                    %% submission after a lost reply harmless.
                    Store = loom_services:store(Options),
                    loom_store:transaction(Store, fun() ->
                        case current(Store, Options, Envelope) of
                            {ok, E} ->
                                Spec = {Kind, Effect, Digest, Pause}, Policy = recovery(Options, Envelope),
                                Reply = case run_pause(Options, Store, Envelope, Key, Kind) of
                                    {paused, Command} -> pause_entry(Store, Envelope, E, Key, Command);
                                    running when Breaker =:= none -> begin_current(Store, Envelope, E, Key, Spec, Policy);
                                    running -> guarded(Options, Store, Envelope, E, Key, Spec, Policy, Breaker, Wait)
                                end,
                                ok = compensated(Store, Envelope, Key, Undo),
                                ok = schema_attached(Store, Envelope, Key, OutputSchema),
                                ok = retry_attached(Store, Envelope, Key, Retry),
                                idempotency(Reply, Kind, Envelope, Key);
                            Error -> Error
                        end
                    end);
                Error -> Error
            end;
        {true, {error, Code}, _} -> err(Code);
        _ -> err(invalid_request)
    end.

%% What an entry begun by `Request` would record (loom_replay): its kind, effect
%% and input digest, computed as a real begin does, without recording anything.
%% A `respond` answers a wait and records no entry of its own.
replay_spec(#{kind := respond}) -> respond;
replay_spec(#{kind := rate_limit, limiter := Name} = R) ->
    spec(rate_limit, read_only, #{<<"limiter">> => Name, <<"key">> => maps:get(limit_key, R, null),
        <<"units">> => maps:get(units, R, 1)});
replay_spec(#{kind := score, name := Name, value := Value} = R) ->
    spec(score, read_only, #{<<"name">> => Name, <<"value">> => Value, <<"comment">> => maps:get(comment, R, null)});
replay_spec(#{kind := rate_limit_settle, acquired_key := Of, units := Used}) ->
    spec(rate_limit_settle, read_only, #{<<"acquired_key">> => Of, <<"units">> => Used});
replay_spec(#{kind := Kind} = R) when Kind =:= memory_get; Kind =:= memory_list; Kind =:= memory_put; Kind =:= memory_delete ->
    case memory_input(Kind, R) of
        {ok, Input} -> spec(Kind, memory_effect(Kind), Input);
        error -> err(invalid_request)
    end;
replay_spec(#{key := Key} = R) ->
    case {valid_key(Key), normalize(R)} of
        {true, {ok, Kind, Effect, Input, _}} -> spec(Kind, Effect, Input);
        {true, {error, Code}} -> err(Code);
        _ -> err(invalid_request)
    end;
replay_spec(_) -> err(invalid_request).

spec(Kind, Effect, Input) ->
    case digest(Input) of
        {ok, Digest} -> {ok, Kind, Effect, Digest};
        Error -> Error
    end.

%% The signal an unpause delivers to steps that yielded at a paused run's call.
pause_signal() -> <<"loom:unpause">>.

%% The signal an answer (loom_workflow answer) delivers to a step that asked.
answer_signal() -> <<"loom:answer">>.

%% A paused run (loom_workflow pause): a call or spawn that would run now
%% yields instead; a recorded result is still returned.
run_pause(Options, Store, #{workflow_id := W, task_id := T} = Envelope, Key, Kind) when Kind =:= call; Kind =:= spawn ->
    {ok, P} = loom_store:get(Store, projects, W),
    Recorded = case loom_store:get(Store, journal_entries, id(Envelope, Key)) of
        {ok, #journal_entry{data = #{status := S}}} when S =/= open -> true;
        _ -> false
    end,
    case {loom_workflow:metadata(P), Recorded} of
        {_, true} -> running;
        {#{pause := #{command_id := Command}}, false} -> {paused, Command};
        %% A breakpoint on this call (loom_breakpoint) pauses the run here.
        _ -> loom_breakpoint:at_call(P, T, Key, Options)
    end;
run_pause(_, _, _, _, _) -> running.

%% The step waits for the unpause under `<key>#pause:<command>`, like a sleep.
pause_entry(Store, Envelope, E, Key, Command) ->
    PauseKey = <<Key/binary, "#pause:", Command/binary>>, Id = id(Envelope, PauseKey), Now = loom_clock:now_ms(),
    case loom_store:get(Store, journal_entries, Id) of
        {ok, #journal_entry{data = #{status := waiting}}} -> {ok, #{state => yield}};
        Found ->
            case {Found =/= {error, not_found} orelse length(entries(Store, Envelope)) < ?MAX_ENTRIES,
                    yields(Store, Envelope) < ?MAX_YIELDS} of
                {false, _} -> err(journal_limit_reached);
                {_, false} -> err(journal_yield_limit);
                _ ->
                    {ok, Digest} = digest(#{<<"pause">> => Command}),
                    Base = #{version => 1, key => PauseKey, kind => wait, effect => read_only, input_digest => Digest,
                        attempt_id => E#execution.id, generation => E#execution.attempt, began_at_unix_ms => Now,
                        finished_at_unix_ms => null, result => null, receipt_ref => null, reused_count => 0},
                    wait_entry(Store, Envelope, Id, Base, #{signal_name => pause_signal(), timeout_ms => ?MAX_PAUSE_MS}, Now)
            end
    end.

%% Does an injected crash (loom_fault) fire at this point of call `Key`?
fault(Options, #{workflow_id := W, task_id := T, generation := G}, Key, At) ->
    loom_fault:hit(Options, crash, #{workflow_id => W, task_id => T, generation => G, key => Key, at => At});
fault(_, _, _, _) -> false.

%% Sleep until an absolute time: the digest holds the time, so every attempt
%% matches the recorded entry; the duration is fixed when it is first recorded.
normalize(#{kind := sleep, until_unix_ms := U}) when is_integer(U), U >= 0, U =< 9007199254740991 ->
    case max(1, U - loom_clock:now_ms()) of
        %% Further away than any run may last: refused, never cut short.
        D when D > ?MAX_PAUSE_MS -> error;
        D -> {ok, sleep, read_only, #{<<"until_unix_ms">> => U}, #{duration_ms => D}}
    end;
normalize(#{kind := sleep, duration_ms := D}) when is_integer(D), D >= 1, D =< ?MAX_PAUSE_MS ->
    {ok, sleep, read_only, #{<<"duration_ms">> => D}, #{duration_ms => D}};
normalize(#{kind := wait, signal_name := _, timeout_ms := _, signal_schema := Schema} = R) when Schema =/= null ->
    case {loom_input_schema:valid(Schema), normalize(maps:remove(signal_schema, R))} of
        {ok, {ok, wait, Effect, Input, Pause}} ->
            {ok, wait, Effect, Input#{<<"signal_schema">> => Schema}, Pause#{ask => #{signal_schema => Schema}}};
        {ok, Other} -> Other;
        _ -> {error, invalid_signal_schema}
    end;
normalize(#{kind := wait, signal_name := S, timeout_ms := T})
        when is_binary(S), is_integer(T), T >= 1, T =< ?MAX_PAUSE_MS ->
    case valid_key(S) of
        true -> {ok, wait, read_only, #{<<"signal_name">> => S, <<"timeout_ms">> => T}, #{signal_name => S, timeout_ms => T}};
        false -> error
    end;
%% Ask a person (loom_workflow answer): a wait for the reserved answer signal
%% that also records the question and the schema its answer must satisfy.
normalize(#{kind := ask, question := Q, timeout_ms := T} = R)
        when is_integer(T), T >= 1, T =< ?MAX_PAUSE_MS ->
    Schema = maps:get(answer_schema, R, null),
    case {Schema =:= null orelse loom_input_schema:valid(Schema) =:= ok, bounded(Q)} of
        {true, {ok, _}} ->
            {ok, wait, read_only, #{<<"ask">> => Q, <<"answer_schema">> => Schema, <<"timeout_ms">> => T},
                #{signal_name => answer_signal(), timeout_ms => T, ask => #{question => Q, answer_schema => Schema}}};
        {false, _} -> {error, invalid_answer_schema};
        _ -> error
    end;
%% Receive the next message sent to the run (loom_inbox): at once if one is
%% queued, else wait up to `timeout_ms`; a zero timeout never waits.
normalize(#{kind := 'receive', timeout_ms := T}) when is_integer(T), T >= 0, T =< ?MAX_PAUSE_MS ->
    {ok, wait, read_only, #{<<"receive">> => true, <<"timeout_ms">> => T},
        #{signal_name => loom_inbox:signal_name(), timeout_ms => T, inbox => true}};
%% Wait for the first of several things (loom_signal, loom_inbox,
%% loom_event_wait): named branches, each a signal, the run's next message or an
%% event, and a timeout. The entry is a wait for the reserved signal `loom:any`
%% whose branches each accept one delivery name; its result is `{name, value}`,
%% or `{name: "timeout", value: null}`.
normalize(#{kind := wait_any, branches := Bs, timeout_ms := T})
        when is_list(Bs), length(Bs) >= 1, length(Bs) =< 8, is_integer(T), T >= 0, T =< ?MAX_PAUSE_MS ->
    Converted = [any_branch(B) || B <- Bs],
    case lists:member(error, Converted) of
        true -> {error, invalid_wait_branches};
        false ->
            Native = [N || {N, _} <- Converted],
            Names = [N || #{name := N} <- Native], Accepts = [A || #{accept := A} <- Native],
            case length(lists:usort(Names)) =:= length(Names) andalso length(lists:usort(Accepts)) =:= length(Accepts) of
                true ->
                    {ok, wait, read_only, #{<<"any">> => [J || {_, J} <- Converted], <<"timeout_ms">> => T},
                        #{signal_name => any_signal(), timeout_ms => T, any => Native}};
                false -> {error, invalid_wait_branches}
            end
    end;
%% Create a waitpoint token that delivers this step's signal `signal_name`.
%% A code patch marker: whether this step runs the patched code (patched/3).
normalize(#{kind := patch}) -> {ok, patch, read_only, #{<<"patch">> => true}, #{patch => true}};
normalize(#{kind := token, signal_name := S}) when is_binary(S) ->
    case valid_key(S) of
        true -> {ok, token, read_only, #{<<"signal_name">> => S}, #{token => S}};
        false -> error
    end;
%% Continue as a new run: the same definition with fresh input, deadline and journal.
normalize(#{kind := continue} = R) ->
    {ok, continue, idempotent_mutation, maps:get(input, R, null), #{continue => maps:get(input, R, null)}};
%% Wait in code for the next published event of a type whose payload matches.
normalize(#{kind := event, event_type := Type, timeout_ms := T} = R)
        when is_binary(Type), byte_size(Type) =< 200, is_integer(T), T >= 1, T =< ?MAX_PAUSE_MS ->
    case {valid_key(Type), event_filter(maps:get(filter, R, []))} of
        {true, {ok, Filter}} ->
            %% Digest the normalized filter: embedded callers pass atom keys.
            Json = [condition_json(C) || C <- Filter],
            {ok, wait, read_only, #{<<"event_type">> => Type, <<"filter">> => Json, <<"timeout_ms">> => T},
                #{signal_name => loom_event_wait:signal_name(Type), timeout_ms => T,
                  event => #{type => Type, filter => Filter}}};
        _ -> error
    end;
%% A detached spawn starts a top-level run that outlives this one; it is part of
%% the entry's identity, so an attempt that changes it diverges.
normalize(#{kind := spawn, child := Name} = R) when is_binary(Name) ->
    Input = maps:get(input, R, null),
    case maps:get(detached, R, false) of
        false ->
            {ok, spawn, idempotent_mutation, #{<<"child">> => Name, <<"input">> => Input}, #{child => Name, input => Input}};
        true ->
            {ok, spawn, idempotent_mutation, #{<<"child">> => Name, <<"input">> => Input, <<"detached">> => true},
                #{child => Name, input => Input, detached => true}};
        _ -> error
    end;
normalize(#{kind := join, keys := Keys}) when is_list(Keys), length(Keys) >= 1, length(Keys) =< 64 ->
    case lists:all(fun valid_key/1, Keys) andalso length(lists:usort(Keys)) =:= length(Keys) of
        true -> {ok, join, read_only, Keys, #{keys => Keys}};
        false -> error
    end;
%% A call may reuse a result recorded by an earlier run with the same input
%% (`cache`, loom_step_cache): only read_only and billable calls.
normalize(#{effect := Effect} = R) ->
    case {maps:get(kind, R, call) =:= call andalso lists:member(Effect, ?EFFECTS), maps:find(cache, R)} of
        {false, _} -> error;
        {true, error} -> {ok, call, Effect, maps:get(input, R, null), none};
        {true, {ok, null}} -> {ok, call, Effect, maps:get(input, R, null), none};
        {true, {ok, Cache}} ->
            case {loom_step_cache:request(Cache), loom_step_cache:cacheable(Effect)} of
                {{ok, C}, true} -> {ok, call, Effect, maps:get(input, R, null), #{cache => C}};
                {{ok, _}, false} -> {error, cache_requires_read_only_or_billable};
                _ -> error
            end
    end;
normalize(_) -> error.

%% One branch of a wait_any (atom or binary keys): `name` and exactly one of
%% `signal` (with an optional `schema`), `message: true` or `event` (with an
%% optional `filter`). Returns {Native, Json} or error.
any_branch(B) when is_map(B) ->
    G = fun(K) -> maps:get(K, B, maps:get(atom_to_binary(K), B, undefined)) end,
    Known = [name, signal, schema, message, event, filter, child],
    KnownKeys = lists:all(fun(K) -> lists:member(K, Known) orelse lists:member(K, [atom_to_binary(A) || A <- Known]) end,
        maps:keys(B)),
    Name = G(name),
    %% Exactly one of signal, message, event and child.
    Kinds = length([V || V <- [G(signal), G(message), G(event), G(child)], V =/= undefined]),
    case KnownKeys andalso Kinds =:= 1 andalso valid_key(Name) andalso Name =/= <<"timeout">> of
        false -> error;
        true ->
            case {G(signal), G(message), G(event)} of
                %% A child run this step started with spawn (under that key) finishing.
                {undefined, undefined, undefined} ->
                    Key = G(child),
                    case valid_key(Key) andalso map_size(B) =:= 2 of
                        true -> {#{name => Name, kind => child, accept => <<"child:", Key/binary>>, spawn_key => Key},
                                 #{<<"name">> => Name, <<"child">> => Key}};
                        false -> error
                    end;
                {S, undefined, undefined} when is_binary(S) ->
                    Schema = case G(schema) of undefined -> null; Sc -> Sc end,
                    %% Reserved delivery names: Loom's own (loom:...) and events'.
                    Reserved = prefixed(S, <<"loom:">>) orelse prefixed(S, <<"event:">>),
                    case valid_key(S) andalso not Reserved andalso G(filter) =:= undefined
                            andalso (Schema =:= null orelse loom_input_schema:valid(Schema) =:= ok) of
                        true -> {#{name => Name, kind => signal, accept => S, signal_schema => Schema},
                                 #{<<"name">> => Name, <<"signal">> => S, <<"schema">> => Schema}};
                        false -> error
                    end;
                {undefined, true, undefined} when map_size(B) =:= 2 ->
                    {#{name => Name, kind => message, accept => loom_inbox:signal_name()},
                     #{<<"name">> => Name, <<"message">> => true}};
                {undefined, undefined, Type} when is_binary(Type) ->
                    case {valid_key(Type) andalso byte_size(Type) =< 200 andalso G(schema) =:= undefined,
                          event_filter(case G(filter) of undefined -> []; F -> F end)} of
                        {true, {ok, Filter}} ->
                            {#{name => Name, kind => event, accept => loom_event_wait:signal_name(Type),
                               event_type => Type, filter => Filter},
                             #{<<"name">> => Name, <<"event">> => Type, <<"filter">> => [condition_json(C) || C <- Filter]}};
                        _ -> error
                    end;
                _ -> error
            end
    end;
any_branch(_) -> error.

prefixed(S, P) -> byte_size(S) >= byte_size(P) andalso binary:part(S, 0, byte_size(P)) =:= P.

%% Up to 8 conditions, each a key path and exactly one operator, or an `any_of` /
%% `all_of` group of conditions (loom_condition).
event_filter(Filter) when is_list(Filter), length(Filter) =< 8 ->
    Converted = [condition(C) || C <- Filter],
    case lists:member(error, Converted) of true -> error; false -> {ok, Converted} end;
event_filter(_) -> error.
condition(C) ->
    case native(C, 0) of
        error -> error;
        Native -> case loom_condition:valid(Native) of ok -> Native; _ -> error end
    end.
%% Embedded callers pass atom keys, remote workers binary keys.
native(C, Depth) when is_map(C), Depth < 8 ->
    Names = [path | loom_condition:operators() ++ loom_condition:groups()],
    Keyed = [{key(K, Names), V} || {K, V} <- maps:to_list(C)],
    case lists:keymember(error, 1, Keyed) of
        true -> error;
        false ->
            Native = maps:from_list(Keyed),
            case [G || G <- loom_condition:groups(), maps:is_key(G, Native)] of
                [G] ->
                    Members = maps:get(G, Native),
                    Converted = case is_list(Members) of true -> [native(M, Depth + 1) || M <- Members]; false -> [error] end,
                    case lists:member(error, Converted) of true -> error; false -> Native#{G => Converted} end;
                _ ->
                    Path = maps:get(path, Native, undefined),
                    case is_list(Path) andalso length(Path) =< 16 andalso lists:all(fun is_binary/1, Path) of
                        true -> Native;
                        false -> error
                    end
            end
    end;
native(_, _) -> error.
condition_json(C) ->
    maps:from_list([{atom_to_binary(K), case lists:member(K, loom_condition:groups()) of
        true -> [condition_json(M) || M <- V];
        false -> V
    end} || {K, V} <- maps:to_list(C)]).
key(K, Names) when is_atom(K) -> case lists:member(K, Names) of true -> K; false -> error end;
key(K, Names) when is_binary(K) -> case [N || N <- Names, atom_to_binary(N) =:= K] of [N] -> N; [] -> error end;
key(_, _) -> error.

any_signal() -> <<"loom:any">>.

%% A wait_any: the run's next message (when a branch takes messages) completes
%% it at once; otherwise it waits, watching the events its event branches name.
any_entry(Store, Envelope, Id, Base, #{any := Branches0} = Pause, Now) ->
    Spawned = maps:from_list([{K, C} || #journal_entry{data = D = #{key := K, kind := spawn, status := completed,
        child_workflow_id := C}} <- entries(Store, Envelope), maps:get(detached, D, false) =:= false]),
    Branches = [case B of
        #{kind := child, spawn_key := K} -> B#{child_workflow_id => maps:get(K, Spawned, null)};
        _ -> B
    end || B <- Branches0],
    case [B || B = #{kind := child, child_workflow_id := null} <- Branches] of
        [] -> any_entry_known(Store, Envelope, Id, Base, Pause#{any => Branches}, Now);
        _ -> err(join_unknown_child)
    end.

any_entry_known(Store, Envelope, Id, Base, #{any := Branches} = Pause, Now) ->
    case any_child_finished(Store, Branches) of
        {Name, Value} ->
            completed_entry(Store, Id, Base#{any => Branches, wait_outcome => signalled},
                #{<<"name">> => Name, <<"value">> => Value});
        none -> any_entry_open(Store, Envelope, Id, Base, Pause, Now)
    end.

%% The first child branch (in branch order) whose run finished, with its result.
any_child_finished(Store, Branches) ->
    Done = [{Name, child_result(Store, P, ?MAX_VALUE_BYTES - 64)}
        || #{kind := child, name := Name, child_workflow_id := C} <- Branches,
           {ok, P} <- [loom_store:get(Store, projects, C)],
           loom_workflow:terminal(P#project.status) orelse P#project.status =:= rejected],
    case Done of [] -> none; [First | _] -> First end.

any_entry_open(Store, Envelope, Id, Base, #{any := Branches} = Pause, Now) ->
    Message = [N || #{kind := message, name := N} <- Branches],
    Taken = case Message of
        [] -> empty;
        _ -> loom_inbox:begin_receive(Store, Envelope)
    end,
    case Taken of
        {message, M} ->
            completed_entry(Store, Id, Base#{any => Branches, wait_outcome => signalled},
                #{<<"name">> => hd(Message), <<"value">> => M});
        in_use -> err(inbox_in_use);
        empty ->
            Reply = wait_entry(Store, Envelope, Id, Base#{any => Branches}, maps:remove(any, Pause), Now),
            [ok = loom_event_wait:watch_wait(Store, Envelope, maps:get(key, Base), Type, Filter)
                || #{kind := event, event_type := Type, filter := Filter} <- Branches],
            Reply
    end.

%% A call's stable idempotency key: the same for every attempt of this entry, so
%% tools can pass it to APIs that deduplicate.
idempotency({ok, Reply}, call, #{workflow_id := W, task_id := T}, Key) ->
    Hash = binary:encode_hex(crypto:hash(sha256, term_to_binary({loom_idempotency_v1, W, T, Key})), lowercase),
    {ok, Reply#{idempotency_key => <<"loom_", (binary:part(Hash, 0, 40))/binary>>}};
idempotency(Reply, _, _, _) -> Reply.

%% The registration's recovery policy, with the defaults of autonomous recovery:
%% an uncertain effect goes to the replacement attempt, and what nothing settles
%% is surfaced to the code as `uncertain` (R3) instead of waiting for a person.
-define(RECOVERY_DEFAULTS, #{billable => retry, uncertain => reconcile, on_unresolved => surface}).
recovery(Options, #{operation := Name, operation_version := Version}) ->
    Declared = maps:get(recovery, loom_operations:find({Name, Version}, Options, #{}), #{}),
    maps:merge(?RECOVERY_DEFAULTS, Declared);
recovery(_, _) -> ?RECOVERY_DEFAULTS.

%% May the replacement attempt take over an entry its lost predecessor left open?
takeover(Effect, Policy) ->
    safe(Effect) orelse (Effect =:= billable andalso maps:get(billable, Policy) =:= retry).

%% An uncertain mutation the step's reconcile check may settle on the next attempt.
reconcilable(Effect, Policy) ->
    Effect =:= uncertain_mutation andalso maps:get(uncertain, Policy) =:= reconcile.

begin_current(Store, Envelope, E, Key, {Kind, Effect, Digest, Pause}, Policy) ->
    Id = id(Envelope, Key), Now = loom_clock:now_ms(),
    Attempt = E#execution.id,
    case rewound(refused(loom_store:get(Store, journal_entries, Id), Attempt), Kind, Effect, Digest) of
        {error, not_found} ->
            case {length(entries(Store, Envelope)) < ?MAX_ENTRIES, Kind =:= call orelse yields(Store, Envelope) < ?MAX_YIELDS} of
                {true, true} ->
                    Base = #{version => 1, key => Key, kind => Kind, effect => Effect,
                        input_digest => Digest, attempt_id => Attempt,
                        generation => E#execution.attempt, began_at_unix_ms => Now,
                        finished_at_unix_ms => null, result => null, receipt_ref => null, reused_count => 0},
                    case Pause of
                        none -> put(Store, Id, Base#{status => open}), {ok, #{state => new}};
                        #{cache := Cache} -> cached_call(Store, Envelope, Id, Base, Cache, Digest);
                        #{child := Name, input := Input} = Spawn ->
                            spawn_entry(Store, Envelope, E, Id, Base, Name, Input, maps:get(detached, Spawn, false));
                        #{continue := Input} -> continue_entry(Store, Envelope, E, Id, Base, Input);
                        #{token := Signal} ->
                            completed_entry(Store, Id, Base, #{<<"token">> => loom_waitpoint:create(Store, Envelope, Signal)});
                        #{patch := true} -> completed_entry(Store, Id, Base, patched(Store, Envelope, Attempt));
                        #{keys := Keys} -> join_entry(Store, Envelope, Id, Base, Keys);
                        #{any := _} -> any_entry(Store, Envelope, Id, Base, Pause, Now);
                        #{inbox := true, timeout_ms := Timeout} ->
                            case loom_inbox:begin_receive(Store, Envelope) of
                                {message, Message} -> completed_entry(Store, Id, Base, Message);
                                empty when Timeout =:= 0 -> completed_entry(Store, Id, Base, null);
                                empty -> wait_entry(Store, Envelope, Id, Base, Pause, Now);
                                in_use -> err(inbox_in_use)
                            end;
                        _ -> wait_entry(Store, Envelope, Id, Base, Pause, Now)
                    end;
                {false, _} -> err(journal_limit_reached);
                {_, false} -> err(journal_yield_limit)
            end;
        {ok, #journal_entry{data = #{status := waiting, kind := Kind, input_digest := Digest}}} ->
            {ok, #{state => yield}};
        %% Submission did not finish before a lost reply or worker: try again.
        {ok, #journal_entry{data = #{status := spawning, kind := SpawnKind, input_digest := Digest} = D}}
                when SpawnKind =:= spawn; SpawnKind =:= continue ->
            {submit, Id, D};
        {ok, #journal_entry{data = D = #{effect := Effect, input_digest := Digest}}} when map_get(kind, D) =:= Kind ->
            resolve(Store, Id, D, Attempt, E#execution.attempt, Policy);
        {ok, _} -> err(journal_divergence)
    end.

guard(none, _) -> true;
guard(Name, Wait) -> valid_key(Name) andalso is_integer(Wait) andalso Wait >= 0 andalso Wait =< 60000.

%% A call with an undo (loom_saga) keeps it on its entry while the entry is
%% open, so a completed or uncertain call is compensated if the run fails.
%% A call's `output_schema`: its completed result is checked when committed.
schema_attached(_, _, _, none) -> ok;
schema_attached(Store, Envelope, Key, Schema) ->
    Id = id(Envelope, Key),
    case loom_store:get(Store, journal_entries, Id) of
        {ok, #journal_entry{data = #{status := open} = D}} -> put(Store, Id, D#{output_schema => Schema});
        _ -> ok
    end.

%% A call's own retry policy, with the fields and bounds of a step's `retry`:
%% after the call raises (commit outcome `retry`), Loom lets it run again up to
%% `max_attempts` tries in all, `initial_delay_ms` apart and then `backoff_factor`
%% times longer each time, at most `max_delay_ms`. Waits within the caller's
%% `wait_ms` happen in the worker; longer ones pause the step like a sleep. Not
%% for uncertain mutations: an exception does not say whether the effect
%% happened (reconcile settles those).
-define(MAX_RETRY_AFTER_MS, 86400000).
-define(RETRY_FIELDS, [max_attempts, initial_delay_ms, backoff_factor, max_delay_ms]).
retry_policy(null, _) -> none;
retry_policy(P, Wait) when is_map(P), is_integer(Wait), Wait >= 0, Wait =< 60000 ->
    Get = fun(K, Default) -> maps:get(K, P, maps:get(atom_to_binary(K), P, Default)) end,
    Known = lists:all(fun(K) -> lists:member(K, ?RETRY_FIELDS ++ [atom_to_binary(F) || F <- ?RETRY_FIELDS]) end,
        maps:keys(P)),
    N = Get(max_attempts, undefined), I = Get(initial_delay_ms, 1000),
    F = Get(backoff_factor, 2), M = Get(max_delay_ms, max(I, 60000)),
    case Known andalso is_integer(N) andalso N >= 2 andalso N =< 100
            andalso is_integer(I) andalso I >= 0 andalso I =< 86400000
            andalso is_integer(F) andalso F >= 1 andalso F =< 10
            andalso is_integer(M) andalso M >= I andalso M =< 86400000 of
        true -> #{max_attempts => N, initial_delay_ms => I, backoff_factor => F, max_delay_ms => M, wait_ms => Wait};
        false -> invalid
    end;
retry_policy(_, _) -> invalid.

retry_attached(_, _, _, none) -> ok;
retry_attached(Store, Envelope, Key, Retry) ->
    Id = id(Envelope, Key),
    case loom_store:get(Store, journal_entries, Id) of
        {ok, #journal_entry{data = #{status := open} = D}} -> put(Store, Id, D#{retry => Retry});
        _ -> ok
    end.

%% The wait before try `Tries + 1`, after `Tries` failed.
retry_delay(#{initial_delay_ms := I, backoff_factor := F, max_delay_ms := M}, Tries) ->
    min(M, I * pow(F, min(Tries - 1, 64))).

pow(_, 0) -> 1;
pow(F, N) -> F * pow(F, N - 1).

compensated(_, _, _, none) -> ok;
compensated(Store, Envelope, Key, Undo) ->
    Id = id(Envelope, Key),
    case loom_store:get(Store, journal_entries, Id) of
        {ok, #journal_entry{data = #{status := open} = D}} -> put(Store, Id, D#{compensate => Undo});
        _ -> ok
    end.

%% A call guarded by a circuit breaker (loom_circuit_breaker): only a call about
%% to run asks the breaker; a recorded or cached result is returned as usual.
%% While the breaker is open the entry is left as it was and the reply is
%% `retry` with `retry_after_ms` when that is within the caller's `wait_ms` (it
%% waits and asks again), else the step pauses like a sleep under `<key>#circuit`
%% and asks again when it resumes. With `when_open => fail` the call is refused
%% with `circuit_open`.
guarded(Options, Store, Envelope, E, Key, Spec, Policy, Breaker, Wait) ->
    Id = id(Envelope, Key),
    Before = loom_store:get(Store, journal_entries, Id),
    case begin_current(Store, Envelope, E, Key, Spec, Policy) of
        {ok, #{state := new}} = Reply ->
            #{workflow_id := W, task_id := T} = Envelope,
            case loom_circuit_breaker:acquire(Options, Store, Breaker, {W, T, Key}) of
                ok ->
                    {ok, #journal_entry{data = D}} = loom_store:get(Store, journal_entries, Id),
                    put(Store, Id, D#{circuit_breaker => Breaker}),
                    Reply;
                Refused ->
                    case Before of
                        {error, not_found} -> ok = loom_store:delete(Store, journal_entries, Id);
                        {ok, Previous} -> ok = loom_store:put(Store, journal_entries, Previous)
                    end,
                    case Refused of
                        {wait, Ms} when Ms =< Wait -> {ok, #{state => retry, retry_after_ms => Ms}};
                        {wait, Ms} -> circuit_pause(Store, Envelope, E, Key, Breaker, Ms);
                        {fail, _} -> err(circuit_open);
                        {error, Code} -> err(Code)
                    end
            end;
        Reply -> Reply
    end.

circuit_pause(Store, Envelope, E, Key, Breaker, Ms) ->
    {ok, Digest} = digest(#{<<"circuit_breaker">> => Breaker}),
    backoff_pause(Store, Envelope, E, <<Key/binary, "#circuit">>, circuit, Digest, #{circuit_breaker => Breaker}, Ms).

%% A retry backoff longer than the worker waits: the step sleeps under `<key>#retry`.
retry_pause(Store, Envelope, E, Key, Ms) ->
    {ok, Digest} = digest(#{<<"retry_of">> => Key}),
    backoff_pause(Store, Envelope, E, <<Key/binary, "#retry">>, retry, Digest, #{retry_of => Key}, Ms).

backoff_pause(Store, Envelope, E, PauseKey, Kind, Digest, Extra, Ms) ->
    Id = id(Envelope, PauseKey), Now = loom_clock:now_ms(),
    Fits = case loom_store:get(Store, journal_entries, Id) of
        {ok, _} -> true;
        _ -> length(entries(Store, Envelope)) < ?MAX_ENTRIES
    end,
    case {Fits, yields(Store, Envelope) < ?MAX_YIELDS} of
        {false, _} -> err(journal_limit_reached);
        {_, false} -> err(journal_yield_limit);
        _ ->
            Base = maps:merge(#{version => 1, key => PauseKey, kind => Kind, effect => read_only, input_digest => Digest,
                attempt_id => E#execution.id, generation => E#execution.attempt, began_at_unix_ms => Now,
                finished_at_unix_ms => null, result => null, receipt_ref => null, reused_count => 0}, Extra),
            wait_entry(Store, Envelope, Id, Base, #{duration_ms => Ms}, Now)
    end.

%% A copy from the run this one was rewound from (loom_rewind) that this run has
%% not used yet: reused when the call is the same, replaced when it changed.
rewound({ok, #journal_entry{data = #{rewound := true} = D} = J}, Kind, Effect, Digest) ->
    case D of
        #{kind := Kind, effect := Effect, input_digest := Digest} -> {ok, J#journal_entry{data = maps:remove(rewound, D)}};
        _ -> {error, not_found}
    end;
rewound(Found, _, _, _) -> Found.

%% A call whose output an earlier attempt's output_schema refused runs again:
%% the step's retry exists to get another answer.
refused({ok, #journal_entry{data = #{status := failed, refused_output := _, attempt_id := Other}}}, Attempt)
        when Other =/= Attempt -> {error, not_found};
refused(Found, _) -> Found.

%% A recorded result of an earlier run with this input is this entry's result;
%% otherwise the call runs and its completed result is stored on commit.
cached_call(Store, Envelope, Id, Base, Cache, Digest) ->
    Namespace = loom_step_cache:call_namespace(Envelope, Cache),
    case loom_step_cache:lookup(Store, maps:get(scope, Envelope), Namespace, Digest) of
        {hit, Value, Source} ->
            put(Store, Id, Base#{status => completed, result => Value, cached_from => Source,
                finished_at_unix_ms => loom_clock:now_ms()}),
            {ok, #{state => completed, result => Value, cached => true}};
        miss ->
            put(Store, Id, Base#{status => open, cache => #{namespace => Namespace, ttl_ms => maps:get(ttl_ms, Cache)}}),
            {ok, #{state => new}}
    end.

%% A patch marker reached for the first time: the step runs the patched code
%% unless an earlier attempt recorded entries this attempt has not replayed,
%% that is, it already went past this point under code without the marker.
%% Copies a rewind carried over (`rewound_from`) are not this step's history.
%% The answer is recorded, so every later attempt takes the same branch.
patched(Store, Envelope, Attempt) ->
    not lists:any(fun(#journal_entry{data = D}) ->
        maps:get(attempt_id, D, none) =/= Attempt andalso maps:get(last_reused_by, D, none) =/= Attempt
            andalso not maps:is_key(rewound_from, D)
    end, entries(Store, Envelope)).

completed_entry(Store, Id, Base, Result) ->
    put(Store, Id, Base#{status => completed, result => Result, finished_at_unix_ms => loom_clock:now_ms()}),
    {ok, #{state => completed, result => Result}}.

rate_current(Options, Store, Envelope, E, Key, Digest, {Name, LimitKey, Units} = Request, Wait) ->
    Id = id(Envelope, Key), Attempt = E#execution.id,
    Now = loom_clock:now_ms(),
    Fresh = fun() ->
        #{version => 1, key => Key, kind => rate_limit, effect => read_only, input_digest => Digest,
            attempt_id => Attempt, generation => E#execution.attempt, began_at_unix_ms => Now,
            finished_at_unix_ms => null, result => null, receipt_ref => null, reused_count => 0,
            limiter => Name, limit_key => LimitKey, units => Units, granted => false}
    end,
    case loom_store:get(Store, journal_entries, Id) of
        {error, not_found} ->
            case length(entries(Store, Envelope)) < ?MAX_ENTRIES of
                true -> acquire_entry(Options, Store, Envelope, Id, Fresh(), Request, Wait, Now);
                false -> err(journal_limit_reached)
            end;
        %% A rewound run takes its own units: the copy is replaced.
        {ok, #journal_entry{data = #{rewound := true}}} ->
            acquire_entry(Options, Store, Envelope, Id, Fresh(), Request, Wait, Now);
        {ok, #journal_entry{data = #{kind := rate_limit, input_digest := Digest, granted := true} = D}} ->
            resolve(Store, Id, D, Attempt, E#execution.attempt, #{});
        {ok, #journal_entry{data = #{kind := rate_limit, input_digest := Digest, status := waiting}}} ->
            {ok, #{state => yield}};
        %% Woken after a yield: ask again for the same units.
        {ok, #journal_entry{data = #{kind := rate_limit, input_digest := Digest} = D}} ->
            acquire_entry(Options, Store, Envelope, Id,
                D#{attempt_id => Attempt, generation => E#execution.attempt, status => open}, Request, Wait, Now);
        {ok, _} -> err(journal_divergence)
    end.

acquire_entry(Options, Store, Envelope, Id, Entry, {_, _, Units} = Request, Wait, Now) ->
    case loom_rate_limit:acquire(Options, Store, maps:get(scope, Envelope), Request) of
        {ok, Remaining} ->
            Result = #{<<"units">> => Units, <<"remaining">> => Remaining},
            put(Store, Id, Entry#{status => completed, granted => true, result => Result, finished_at_unix_ms => Now}),
            {ok, #{state => completed, result => Result}};
        {wait, Ms} when Ms =< Wait -> {ok, #{state => retry, retry_after_ms => Ms}};
        {wait, Ms} ->
            case yields(Store, Envelope) < ?MAX_YIELDS of
                true -> wait_entry(Store, Envelope, Id, Entry, #{duration_ms => Ms}, Now);
                false -> err(journal_yield_limit)
            end;
        {error, {unknown_rate_limiter, _}} -> err(rate_limiter_not_configured);
        {error, units_exceed_limit} -> err(rate_limit_units_exceed_limit)
    end.

settle_current(Options, Store, Envelope, E, Key, Digest, Of, Used) ->
    Id = id(Envelope, Key), Attempt = E#execution.id,
    case loom_store:get(Store, journal_entries, Id) of
        {error, not_found} ->
            AcquiredId = id(Envelope, Of),
            case loom_store:get(Store, journal_entries, AcquiredId) of
                {ok, #journal_entry{data = #{kind := rate_limit, granted := true, settled_units := _}}} ->
                    err(rate_limit_already_settled);
                {ok, #journal_entry{data = A = #{kind := rate_limit, granted := true, limiter := Name,
                        limit_key := LimitKey, units := Units}}} ->
                    case length(entries(Store, Envelope)) < ?MAX_ENTRIES of
                        false -> err(journal_limit_reached);
                        true ->
                            Delta = Used - Units,
                            case loom_rate_limit:settle(Options, Store, maps:get(scope, Envelope), {Name, LimitKey}, Delta) of
                                ok ->
                                    put(Store, AcquiredId, A#{settled_units => Used}),
                                    Now = loom_clock:now_ms(),
                                    completed_entry(Store, Id, #{version => 1, key => Key, kind => rate_limit_settle,
                                        effect => read_only, input_digest => Digest, attempt_id => Attempt,
                                        generation => E#execution.attempt, began_at_unix_ms => Now,
                                        finished_at_unix_ms => null, result => null, receipt_ref => null,
                                        reused_count => 0}, #{<<"delta">> => Delta});
                                {error, _} -> err(rate_limiter_not_configured)
                            end
                    end;
                _ -> err(rate_limit_not_acquired)
            end;
        {ok, #journal_entry{data = #{kind := rate_limit_settle, input_digest := Digest} = D}} ->
            resolve(Store, Id, D, Attempt, E#execution.attempt, #{});
        {ok, _} -> err(journal_divergence)
    end.

%% A listing: up to `limit` (20, at most 100) keys starting with `prefix` after
%% the `after` cursor, recorded with their values within the journal's 64 KiB.
memory_input(memory_list, R) ->
    Name = maps:get(store, R, undefined), Prefix = maps:get(prefix, R, <<>>),
    After = maps:get('after', R, <<>>), Limit = maps:get(limit, R, 20),
    Text = fun(T) -> T =:= <<>> orelse valid_key(T) end,
    case valid_key(Name) andalso Text(Prefix) andalso Text(After)
            andalso is_integer(Limit) andalso Limit >= 1 andalso Limit =< 100 of
        true -> {ok, #{<<"store">> => Name, <<"prefix">> => Prefix, <<"after">> => After, <<"limit">> => Limit}};
        false -> error
    end;
memory_input(Kind, R) ->
    Name = maps:get(store, R, undefined), MemoryKey = maps:get(memory_key, R, undefined),
    Expected = maps:get(expected_revision, R, null), Ttl = maps:get(ttl_ms, R, null),
    case valid_key(Name) andalso valid_key(MemoryKey)
            andalso (Expected =:= null orelse is_integer(Expected) andalso Expected >= 0 andalso Expected =< 9007199254740991)
            andalso (Ttl =:= null orelse Kind =:= memory_put andalso is_integer(Ttl) andalso Ttl >= 1000 andalso Ttl =< 315360000000) of
        false -> error;
        true when Kind =:= memory_get -> {ok, #{<<"store">> => Name, <<"key">> => MemoryKey}};
        true when Kind =:= memory_put, Ttl =:= null ->
            {ok, #{<<"store">> => Name, <<"key">> => MemoryKey, <<"value">> => maps:get(value, R, null),
                <<"expected_revision">> => Expected}};
        true when Kind =:= memory_put ->
            {ok, #{<<"store">> => Name, <<"key">> => MemoryKey, <<"value">> => maps:get(value, R, null),
                <<"expected_revision">> => Expected, <<"ttl_ms">> => Ttl}};
        true -> {ok, #{<<"store">> => Name, <<"key">> => MemoryKey, <<"expected_revision">> => Expected}}
    end.

score_current(Options, Store, Envelope, E, Key, Digest, Name, Value, Comment) ->
    Id = id(Envelope, Key), Attempt = E#execution.id,
    case loom_store:get(Store, journal_entries, Id) of
        {ok, #journal_entry{data = #{kind := score, input_digest := Digest} = D}} ->
            case resolve(Store, Id, D, Attempt, E#execution.attempt, #{}) of
                {ok, R} -> {ok, R, []};
                Error -> Error
            end;
        {ok, _} -> err(journal_divergence);
        {error, not_found} ->
            case length(entries(Store, Envelope)) < ?MAX_ENTRIES of
                false -> err(journal_limit_reached);
                true ->
                    {ok, P} = loom_store:get(Store, projects, maps:get(workflow_id, Envelope)),
                    Step = maps:get(id, loom_workflow:step(P, maps:get(task_id, Envelope))),
                    ScoreId = <<"journal-", (binary:encode_hex(crypto:hash(sha256,
                        term_to_binary({maps:get(task_id, Envelope), Key})), lowercase))/binary>>,
                    Score = #{score_id => ScoreId, name => Name, value => Value, comment => Comment,
                        source => #{workflow_id => P#project.id, step_id => Step}},
                    Now = loom_clock:now_ms(),
                    case loom_score:record(Store, Options, P, Score, Now) of
                        {ok, _, Notes} ->
                            Base = #{version => 1, key => Key, kind => score, effect => read_only, input_digest => Digest,
                                attempt_id => Attempt, generation => E#execution.attempt, began_at_unix_ms => Now,
                                finished_at_unix_ms => null, result => null, receipt_ref => null, reused_count => 0},
                            {ok, R} = completed_entry(Store, Id, Base, #{<<"recorded">> => true}),
                            {ok, R, Notes};
                        Error -> Error
                    end
            end
    end.

memory_effect(memory_get) -> read_only;
memory_effect(memory_list) -> read_only;
memory_effect(_) -> idempotent_mutation.

%% A run rewound from another reads memory afresh (it may have changed since);
%% a write it would repeat unchanged is reused, not applied again.
memory_current(Store, Envelope, E, Key, Kind, Digest, Request) ->
    Id = id(Envelope, Key), Attempt = E#execution.id, Effect = memory_effect(Kind),
    Found = case loom_store:get(Store, journal_entries, Id) of
        {ok, #journal_entry{data = #{rewound := true, kind := Read}}} when Read =:= memory_get; Read =:= memory_list ->
            {error, not_found};
        Other -> rewound(Other, Kind, Effect, Digest)
    end,
    case Found of
        {error, not_found} ->
            case length(entries(Store, Envelope)) < ?MAX_ENTRIES of
                false -> err(journal_limit_reached);
                true ->
                    Now = loom_clock:now_ms(),
                    Base = #{version => 1, key => Key, kind => Kind, effect => Effect, input_digest => Digest,
                        attempt_id => Attempt, generation => E#execution.attempt, began_at_unix_ms => Now,
                        finished_at_unix_ms => null, result => null, receipt_ref => null, reused_count => 0,
                        store => maps:get(store, Request), memory_key => maps:get(memory_key, Request, null)},
                    case memory_apply(Store, Envelope, Kind, Request) of
                        {ok, Result} -> completed_entry(Store, Id, Base, Result);
                        {error, Code} -> err(Code)
                    end
            end;
        {ok, #journal_entry{data = #{kind := Kind, input_digest := Digest} = D}} ->
            resolve(Store, Id, D, Attempt, E#execution.attempt, #{});
        {ok, _} -> err(journal_divergence)
    end.

memory_apply(Store, Envelope, memory_list, #{store := Name} = R) ->
    Used = lists:sum([value_size(maps:get(result, D)) || #journal_entry{data = D} <- entries(Store, Envelope)]),
    Budget = min(?MAX_VALUE_BYTES, ?MAX_STEP_BYTES - Used) - 64,
    case Budget > 0 of
        false -> {error, journal_limit_reached};
        true ->
            case loom_memory:page(Store, maps:get(scope, Envelope), Name, maps:get(prefix, R, <<>>),
                    maps:get('after', R, <<>>), maps:get(limit, R, 20), Budget) of
                full -> {error, journal_limit_reached};
                {Entries, Next} -> {ok, #{<<"entries">> => Entries, <<"next">> => Next}}
            end
    end;
memory_apply(Store, Envelope, Kind, #{store := Name, memory_key := MemoryKey} = R) ->
    Scope = maps:get(scope, Envelope), Expected = maps:get(expected_revision, R, null),
    {ok, P} = loom_store:get(Store, projects, maps:get(workflow_id, Envelope)),
    By = #{workflow_id => P#project.id, step_id => maps:get(id, loom_workflow:step(P, maps:get(task_id, Envelope)))},
    case Kind of
        memory_get ->
            case loom_memory:read(Store, Scope, Name, MemoryKey) of
                none -> {ok, #{<<"value">> => null, <<"revision">> => 0}};
                #{value := V, revision := Rev} ->
                    Used = lists:sum([value_size(maps:get(result, D)) || #journal_entry{data = D} <- entries(Store, Envelope)]),
                    case Used + value_size(V) =< ?MAX_STEP_BYTES of
                        true -> {ok, #{<<"value">> => V, <<"revision">> => Rev}};
                        false -> {error, journal_limit_reached}
                    end
            end;
        memory_put ->
            case loom_memory:write(Store, Scope, Name, MemoryKey, maps:get(value, R, null), Expected, By,
                    maps:get(ttl_ms, R, null)) of
                {ok, Rev} -> {ok, #{<<"written">> => true, <<"revision">> => Rev}};
                {conflict, Rev} -> {ok, #{<<"written">> => false, <<"revision">> => Rev}};
                {error, _} = Error -> Error
            end;
        memory_delete ->
            case loom_memory:remove(Store, Scope, Name, MemoryKey, Expected, By) of
                {ok, Deleted} -> {ok, #{<<"deleted">> => Deleted, <<"revision">> => 0}};
                {conflict, Rev} -> {ok, #{<<"deleted">> => false, <<"revision">> => Rev}}
            end
    end.

wait_entry(Store, Envelope, Id, Base, Pause, Now) ->
    Deadline = min(Now + maps:get(duration_ms, Pause, maps:get(timeout_ms, Pause, 0)), workflow_deadline(Store, Envelope)),
    put(Store, Id, maps:merge(Base#{status => waiting, deadline_unix_ms => Deadline,
        signal_name => maps:get(signal_name, Pause, null)}, maps:get(ask, Pause, #{}))),
    case Pause of
        #{event := #{type := Type, filter := Filter}} ->
            loom_event_wait:watch_wait(Store, Envelope, maps:get(key, Base), Type, Filter);
        _ -> ok
    end,
    {ok, #{state => yield}}.

%% A detached run is a top-level run of its own: no nesting depth, deadline or
%% budget from this run, and not cancelled with it. It counts toward
%% `max_children` like a child.
spawn_entry(Store, Envelope, E, Id, Base, Name, Input, Detached) ->
    {ok, P} = loom_store:get(Store, projects, maps:get(workflow_id, Envelope)),
    Step = loom_workflow:step(P, maps:get(task_id, Envelope)),
    case spawn_allowed(Store, P, Step, Name, Detached, length(spawned_children(Store, Envelope))) of
        {error, _} = Refused -> Refused;
        ok ->
            W = loom_workflow:metadata(P),
            Prefix = case Detached of true -> <<"detached-">>; false -> <<"spawn-">> end,
            CommandId = <<Prefix/binary, (binary:encode_hex(crypto:hash(sha256, term_to_binary(
                {P#project.id, maps:get(task_id, Envelope), maps:get(key, Base)}, [deterministic])), lowercase))/binary>>,
            Child = loom_workflow:id(maps:get(instance_id, W), maps:get(scope, maps:get(context, W)), CommandId),
            D = Base#{status => spawning, child => Name, child_input => Input, command_id => CommandId,
                child_workflow_id => Child, attempt_id => E#execution.id, detached => Detached},
            put(Store, Id, D),
            {submit, Id, D}
    end.

%% May a step that started `Count` children start one more, named `Name`? A
%% refusal is not recorded: the step's declaration gives the same one each time.
spawn_allowed(Store, P, Step, Name, Detached, Count) ->
    Spawn = maps:get(spawn, Step, #{definitions => [], max_children => 0}),
    Known = [N || #{name := N} <- maps:get(definitions, Spawn), N =:= Name],
    Depth = case Detached of true -> 0; false -> length(loom_call_usage:ancestors(Store, P)) end,
    case {Known, Count < maps:get(max_children, Spawn), Depth < ?MAX_DEPTH} of
        {[], _, _} -> err(spawn_not_declared);
        {_, false, _} -> err(spawn_limit_reached);
        {_, _, false} -> err(child_depth_exceeded);
        {[_], true, true} -> ok
    end.

%% The successor's identity derives from this run, step and key, so a lost reply
%% or a repeated attempt never starts a second successor.
continue_entry(Store, Envelope, E, Id, Base, Input) ->
    {ok, P} = loom_store:get(Store, projects, maps:get(workflow_id, Envelope)),
    W = loom_workflow:metadata(P),
    CommandId = <<"continue-", (binary:encode_hex(crypto:hash(sha256, term_to_binary(
        {P#project.id, maps:get(task_id, Envelope), maps:get(key, Base)}, [deterministic])), lowercase))/binary>>,
    Next = loom_workflow:id(maps:get(instance_id, W), maps:get(scope, maps:get(context, W)), CommandId),
    D = Base#{status => spawning, child_input => Input, command_id => CommandId,
        child_workflow_id => Next, attempt_id => E#execution.id},
    put(Store, Id, D),
    {submit, Id, D}.

join_entry(Store, Envelope, Id, Base, Keys) ->
    Spawned = maps:from_list([{K, C} || #journal_entry{data = D = #{key := K, kind := spawn, status := completed,
        child_workflow_id := C}} <- entries(Store, Envelope), maps:get(detached, D, false) =:= false]),
    case lists:all(fun(K) -> maps:is_key(K, Spawned) end, Keys) of
        false -> err(join_unknown_child);
        true ->
            D = Base#{children => maps:with(Keys, Spawned)},
            case join_results(Store, D) of
                {ready, Results} ->
                    put(Store, Id, D#{status => completed, result => Results,
                        finished_at_unix_ms => loom_clock:now_ms()}),
                    {ok, #{state => completed, result => Results}};
                pending ->
                    put(Store, Id, D#{status => waiting}),
                    {ok, #{state => yield}}
            end
    end.

%% Every joined child finished: map spawn key to its final status and output.
%% Outputs share the 64 KiB entry bound; a larger one is replaced by null.
join_results(Store, #{children := Children}) ->
    Rows = [{K, loom_store:get(Store, projects, C)} || {K, C} <- lists:sort(maps:to_list(Children))],
    case lists:all(fun({_, {ok, P}}) -> loom_workflow:terminal(P#project.status) orelse
                        P#project.status =:= rejected; (_) -> false end, Rows) of
        false -> pending;
        true ->
            Budget = ?MAX_VALUE_BYTES div max(1, length(Rows)) - 64,
            {ready, maps:from_list([{K, child_result(Store, P, Budget)} || {K, {ok, P}} <- Rows])}
    end.

child_result(Store, P, Budget) ->
    Output = case P#project.status of
        completed ->
            Tasks = loom_store:workflow_records(Store, tasks, P#project.id),
            Deps = lists:append([T#task.dependencies || T <- Tasks]),
            maps:from_list([{T#task.title, loom_workflow:output(T)} || T <- Tasks, not lists:member(T#task.id, Deps)]);
        _ -> null
    end,
    Bounded = case value_size(Output) =< Budget of true -> Output; false -> null end,
    #{<<"status">> => atom_to_binary(P#project.status), <<"workflow_id">> => P#project.id, <<"output">> => Bounded}.

spawned_children(Store, Envelope) ->
    [D || #journal_entry{data = D = #{kind := spawn}} <- entries(Store, Envelope)].

%% Start the successor as this run's owner, under current submit authority.
submit_child(Options, Envelope, Id, #{kind := continue, child_input := Input, command_id := CommandId}) ->
    Store = loom_services:store(Options),
    {ok, P} = loom_store:get(Store, projects, maps:get(workflow_id, Envelope)),
    W = loom_workflow:metadata(P),
    Submission = maps:get(submission, W),
    Command = (maps:with([priority], Submission))#{schema_version => 1, command_id => CommandId,
        host_run_id => CommandId, definition => maps:get(definition, W), input => Input},
    {loom_service, Registry, _} = maps:get(job_sup, Options),
    submitted(Options, Envelope, Id, loom_control:submit_scheduled(Registry,
        Options#{continued_from => P#project.id}, maps:get(context, W), Command));
submit_child(Options, Envelope, Id, #{child := Name, child_input := Input, command_id := CommandId,
        detached := true} = D) ->
    Store = loom_services:store(Options),
    {ok, P} = loom_store:get(Store, projects, maps:get(workflow_id, Envelope)),
    Step = loom_workflow:step(P, maps:get(task_id, Envelope)),
    [Definition] = [Def || #{name := N, definition := Def} <- maps:get(definitions, maps:get(spawn, Step)), N =:= Name],
    W = loom_workflow:metadata(P), C = maps:get(context, W),
    Command = (maps:with([priority, tags, session], maps:get(submission, W)))#{schema_version => 1,
        command_id => CommandId, host_run_id => CommandId, definition => Definition, input => Input},
    {loom_service, Registry, _} = maps:get(job_sup, Options),
    Origin = #{workflow_id => P#project.id, step_id => maps:get(id, Step), key => maps:get(key, D)},
    Submitted = case loom_authorization:check(Options, child_start, C,
            #{workflow_id => P#project.id, step => Step, detached => true}) of
        ok -> loom_control:submit_scheduled(Registry, (maps:merge(Options, maps:with([traceparent], W)))#{
            started_by => Origin}, C, Command);
        Error -> Error
    end,
    submitted(Options, Envelope, Id, Submitted);
submit_child(Options, Envelope, Id, #{child := Name, child_input := Input, command_id := CommandId} = D) ->
    Store = loom_services:store(Options),
    {ok, P} = loom_store:get(Store, projects, maps:get(workflow_id, Envelope)),
    Step = loom_workflow:step(P, maps:get(task_id, Envelope)),
    [Definition] = [Def || #{name := N, definition := Def} <- maps:get(definitions, maps:get(spawn, Step)), N =:= Name],
    Command = #{schema_version => 1, command_id => CommandId, host_run_id => CommandId,
        definition => Definition, input => Input},
    submitted(Options, Envelope, Id,
        loom_children:submit_runtime(Options, P, maps:get(task_id, Envelope), maps:get(key, D), Command)).

%% Record what the submission answered. A refusal counts only while the attempt
%% is live: one that came because the run was stopping is not the step's result,
%% and a rewind would carry it over.
submitted(Options, Envelope, Id, Reply) ->
    Store = loom_services:store(Options),
    case Reply of
        {ok, #{workflow_id := Run}} ->
            Result = #{workflow_id => Run},
            loom_store:transaction(Store, fun() -> settle_spawn(Store, Id, completed, Result) end),
            {ok, #{state => completed, result => Result}};
        {error, #{code := unavailable}} -> Reply;
        {error, #{code := Code}} ->
            Result = #{<<"reason">> => atom_to_binary(Code)},
            loom_store:transaction(Store, fun() ->
                case current(Store, Options, Envelope) of
                    {ok, _} -> settle_spawn(Store, Id, failed, Result), {ok, #{state => failed, result => Result}};
                    Error -> Error
                end
            end)
    end.

settle_spawn(Store, Id, Status, Result) ->
    case loom_store:get(Store, journal_entries, Id) of
        {ok, #journal_entry{data = D = #{status := spawning}}} ->
            put(Store, Id, D#{status => Status, result => Result, finished_at_unix_ms => loom_clock:now_ms()});
        _ -> ok
    end.

respond_entry(Store, Id, Value) ->
    case loom_store:get(Store, journal_entries, Id) of
        {ok, #journal_entry{data = #{kind := wait, status := completed, wait_outcome := signalled} = D}} ->
            case maps:find(response, D) of
                error ->
                    put(Store, Id, D#{response => Value, responded_at_unix_ms => loom_clock:now_ms()}),
                    {ok, #{state => completed}};
                {ok, Value} -> {ok, #{state => completed}};
                {ok, _} -> err(journal_conflict)
            end;
        _ -> err(respond_without_request)
    end.

%% The wait_any branch that accepts delivery `Name` (a signal name, the inbox's
%% or an event's), or none.
any_branch_for(#{any := Branches}, Name) ->
    case [B || B = #{accept := A} <- Branches, A =:= Name] of
        [B] -> B;
        [] -> none
    end;
any_branch_for(_, _) -> none.

%% The step's pending sleep or wait, if any (at most one: the attempt yields).
waiting_entry(Store, #task{project_id = W, id = T}) ->
    case [R || R = #journal_entry{data = #{status := waiting}} <- loom_store:journal_entries(Store, W, T)] of
        [] -> none;
        Rows -> lists:last(lists:sort(fun(#journal_entry{data = A}, #journal_entry{data = B}) ->
            maps:get(began_at_unix_ms, A) =< maps:get(began_at_unix_ms, B) end, Rows))
    end.

%% Complete the pending sleep or wait with its outcome; the caller writes it
%% in the same commit as the step's status change.
resolve_waiting(Store, T, Result, Extra) ->
    case waiting_entry(Store, T) of
        none -> none;
        R -> ok = loom_event_wait:unwatch(Store, T, R#journal_entry.data), resolve_waiting(R, Result, Extra)
    end.

resolve_waiting(Entry, Result, Extra) ->
    case Entry of
        %% A wait_any: a timeout is its own branch; callers that deliver a branch
        %% pass the wrapped {name, value}.
        R = #journal_entry{data = D = #{any := _}} ->
            Wrapped = case Extra of
                #{wait_outcome := timed_out} -> #{<<"name">> => <<"timeout">>, <<"value">> => null};
                _ -> Result
            end,
            {ok, R#journal_entry{data = maps:merge(D#{status => completed, result => Wrapped,
                finished_at_unix_ms => loom_clock:now_ms()}, Extra)}};
        R = #journal_entry{data = D} ->
            {ok, R#journal_entry{data = maps:merge(D#{status => completed, result => Result,
                finished_at_unix_ms => loom_clock:now_ms()}, Extra)}}
    end.

yields(Store, #{workflow_id := W, task_id := T}) ->
    length([E || E = #execution{task_id = Task, status = yielded} <- loom_store:workflow_records(Store, executions, W),
        Task =:= T, E =/= undefined]).

workflow_deadline(Store, #{workflow_id := W}) ->
    {ok, P} = loom_store:get(Store, projects, W),
    maps:get(deadline, loom_workflow:metadata(P)).

resolve(Store, Id, #{status := Status} = D, Attempt, _, _) when Status =:= completed; Status =:= failed; Status =:= uncertain ->
    %% Count each later attempt's reuse once; the recorded result never changes.
    Reused = case maps:get(attempt_id, D) =:= Attempt orelse maps:get(last_reused_by, D, none) =:= Attempt of
        true -> D;
        false -> D#{reused_count => maps:get(reused_count, D, 0) + 1, last_reused_by => Attempt}
    end,
    case Reused =:= D of true -> ok; false -> put(Store, Id, Reused) end,
    {ok, (maps:with([wait_outcome], D))#{state => Status, result => maps:get(result, D),
        reused => maps:get(attempt_id, D) =/= Attempt}};
%% A call between tries (it raised and its retry policy lets it run again): this
%% attempt runs it, once its backoff has passed; it is not a lost call. That
%% holds for an attempt replacing a lost one too: the provider that asked for
%% the wait does not know the worker changed.
resolve(Store, {W, T, Key} = Id, #{status := open, retrying := true} = D, Attempt, Generation, _) ->
    Began = maps:get(began_at_unix_ms, D),
    Wait = case loom_store:get(Store, journal_entries, {W, T, <<Key/binary, "#retry">>}) of
        %% This try's pause. Once it is over the call runs, also when its timer
        %% was moved earlier than `retry_at_unix_ms`.
        {ok, #journal_entry{data = #{began_at_unix_ms := Paused, status := Status}}} when Paused >= Began ->
            case Status of waiting -> yield; _ -> 0 end;
        _ -> maps:get(retry_at_unix_ms, D) - loom_clock:now_ms()
    end,
    case Wait of
        yield -> {ok, #{state => yield}};
        Left when Left > 0 -> {ok, #{state => retry, retry_after_ms => Left}};
        _ ->
            put(Store, Id, (maps:remove(retrying, D))#{attempt_id => Attempt, generation => Generation,
                began_at_unix_ms => loom_clock:now_ms()}),
            {ok, #{state => new}}
    end;
resolve(_, _, #{status := open, attempt_id := Attempt, unresolved := true}, Attempt, _, Policy) -> unknown(Policy);
resolve(_, _, #{status := open, attempt_id := Attempt}, Attempt, _, _) -> {ok, #{state => new}};
resolve(Store, Id, #{status := open, effect := Effect} = D, Attempt, Generation, Policy) ->
    Taken = D#{attempt_id => Attempt, generation => Generation, began_at_unix_ms => loom_clock:now_ms()},
    case {takeover(Effect, Policy), reconcilable(Effect, Policy)} of
        {true, _} -> put(Store, Id, Taken), {ok, #{state => new, resumed => true}};
        %% The effect may or may not have happened: the step's reconcile check
        %% decides, and commits the answer (or runs the call if it never started).
        {_, true} -> put(Store, Id, Taken#{unresolved => true}), unknown(Policy);
        _ -> err(journal_entry_unresolved)
    end.

%% An open uncertain effect handed to this attempt. `on_unresolved` tells the SDK
%% what to do when its reconcile check cannot settle it: with `surface` it records
%% the entry `uncertain` and raises it to the code.
unknown(Policy) -> {ok, #{state => unknown, on_unresolved => maps:get(on_unresolved, Policy)}}.

%% The call raised and has a retry policy: count the try, then answer `retry`
%% (wait in the worker and run it again), `yield` (the step sleeps out a longer
%% backoff) or, when no tries are left, record it failed with `retries_exhausted`.
%% `retry_after_ms` is the least the provider asked to wait; the policy's backoff
%% applies when that is longer.
commit(Options, Envelope, #{key := Key, outcome := retry} = Request) ->
    Error = maps:get(result, Request, null), After = maps:get(retry_after_ms, Request, 0),
    case {valid_key(Key) andalso is_integer(After) andalso After >= 0 andalso After =< ?MAX_RETRY_AFTER_MS, bounded(Error)} of
        {true, {ok, _}} ->
            Store = loom_services:store(Options),
            Reply = loom_store:transaction(Store, fun() ->
                case current(Store, Options, Envelope) of
                    {ok, E} -> retry_current(Options, Store, Envelope, E, Key, Error, After);
                    Other -> Other
                end
            end),
            loom_circuit_breaker:flush(),
            Reply;
        {_, {error, _} = Refused} -> Refused;
        _ -> err(invalid_request)
    end;
commit(Options, Envelope, #{key := Key, outcome := Outcome} = Request)
        when not is_map_key(retry_after_ms, Request),
            (Outcome =:= completed orelse Outcome =:= failed orelse Outcome =:= uncertain) ->
    Result = maps:get(result, Request, null),
    Receipt = maps:get(receipt_ref, Request, null),
    case {valid_key(Key), bounded(Result), Receipt =:= null orelse valid_key(Receipt)} of
        {true, {ok, Size}, true} ->
            Store = loom_services:store(Options),
            case fault(Options, Envelope, Key, after_call) of
                true -> loom_fault:crash(Options, Store, Envelope);
                false ->
                    Reply = loom_store:transaction(Store, fun() ->
                        case current(Store, Options, Envelope) of
                            {ok, E} -> commit_current(Options, Store, Envelope, E, Key, Outcome, Result, Receipt, Size);
                            Error -> Error
                        end
                    end),
                    loom_circuit_breaker:flush(),
                    case fault(Options, Envelope, Key, after_commit) of
                        true -> loom_fault:crash(Options, Store, Envelope);
                        false -> Reply
                    end
            end;
        {_, {error, _} = Error, _} -> Error;
        _ -> err(invalid_request)
    end;
commit(_, _, _) -> err(invalid_request).

commit_current(Options, Store, Envelope, E, Key, Outcome, Result, Receipt, Size) ->
    Id = id(Envelope, Key), Attempt = E#execution.id,
    case loom_store:get(Store, journal_entries, Id) of
        %% Only an effect handed to this attempt as unknown can be recorded uncertain.
        {ok, #journal_entry{data = #{status := open} = D}} when Outcome =:= uncertain, not is_map_key(unresolved, D) ->
            err(invalid_request);
        %% A completed result that does not satisfy the call's output_schema is
        %% recorded as the call's failure: the code gets a step error, and a
        %% later attempt the same one, without the call running again.
        {ok, #journal_entry{data = #{status := open, attempt_id := Attempt, output_schema := Schema} = D}}
                when Outcome =:= completed ->
            case loom_input_schema:check(Schema, Result) of
                ok -> commit_open(Options, Store, Envelope, Id, D, Key, Outcome, Result, Receipt, Size);
                {error, Path, Reason} ->
                    Refused = #{<<"reason">> => <<"output_schema_mismatch">>, <<"path">> => Path,
                        <<"error">> => loom_input_schema:describe(Reason), <<"output">> => Result},
                    case commit_open(Options, Store, Envelope, Id, D#{refused_output => Result}, Key, failed,
                            Refused, Receipt, Size) of
                        {ok, _} -> {ok, #{state => failed, result => Refused}};
                        Error -> Error
                    end
            end;
        {ok, #journal_entry{data = #{status := open, attempt_id := Attempt} = D}} ->
            commit_open(Options, Store, Envelope, Id, D, Key, Outcome, Result, Receipt, Size);
        %% A resent commit of an output the schema refused gets the same answer.
        {ok, #journal_entry{data = #{status := failed, attempt_id := Attempt, refused_output := Result,
                result := Refused}}} when Outcome =:= completed ->
            {ok, #{state => failed, result => Refused}};
        {ok, #journal_entry{data = #{status := Outcome, attempt_id := Attempt, result := Result, receipt_ref := Receipt}}} ->
            {ok, #{state => Outcome, result => Result}};
        {ok, _} -> err(journal_conflict);
        {error, not_found} -> err(journal_entry_missing)
    end.

retry_current(Options, Store, Envelope, E, Key, Error, After) ->
    Id = id(Envelope, Key), Attempt = E#execution.id,
    case loom_store:get(Store, journal_entries, Id) of
        %% A resent commit (a lost reply) gets the same answer; the try is counted once.
        {ok, #journal_entry{data = #{status := open, attempt_id := Attempt, retrying := true} = D}} ->
            case loom_store:get(Store, journal_entries, id(Envelope, <<Key/binary, "#retry">>)) of
                {ok, #journal_entry{data = #{status := waiting, attempt_id := Attempt}}} -> {ok, #{state => yield}};
                _ -> {ok, #{state => retry, retry_after_ms => max(0, maps:get(retry_at_unix_ms, D) - loom_clock:now_ms())}}
            end;
        {ok, #journal_entry{data = #{status := open, attempt_id := Attempt, retry := P} = D}} ->
            Tries = maps:get(tries, D, 0) + 1,
            Tried = D#{tries => Tries, last_error => Error},
            case Tries >= maps:get(max_attempts, P) of
                true ->
                    Failed = #{<<"reason">> => <<"retries_exhausted">>, <<"tries">> => Tries, <<"error">> => Error},
                    case commit_open(Options, Store, Envelope, Id, Tried, Key, failed, Failed, null, value_size(Failed)) of
                        {ok, _} -> {ok, #{state => failed, result => Failed}};
                        Refused -> Refused
                    end;
                false ->
                    Delay = max(retry_delay(P, Tries), After),
                    put(Store, Id, Tried#{retrying => true, retry_at_unix_ms => loom_clock:now_ms() + Delay}),
                    case D of
                        #{circuit_breaker := Breaker} ->
                            #{workflow_id := W, task_id := T} = Envelope,
                            loom_circuit_breaker:called(Options, Store, Breaker, {call, W, T, Key}, failed);
                        _ -> ok
                    end,
                    case Delay =< maps:get(wait_ms, P) of
                        true -> {ok, #{state => retry, retry_after_ms => Delay}};
                        false -> retry_pause(Store, Envelope, E, Key, Delay)
                    end
            end;
        {ok, #journal_entry{data = #{status := failed, attempt_id := Attempt,
                result := #{<<"reason">> := <<"retries_exhausted">>} = Failed}}} ->
            {ok, #{state => failed, result => Failed}};
        {ok, #journal_entry{data = #{status := open, attempt_id := Attempt}}} -> err(invalid_request);
        {ok, _} -> err(journal_conflict);
        {error, not_found} -> err(journal_entry_missing)
    end.

commit_open(Options, Store, Envelope, Id, D, Key, Outcome, Result, Receipt, Size) ->
    Used = lists:sum([value_size(maps:get(result, Other)) || #journal_entry{id = OtherId, data = Other} <- entries(Store, Envelope), OtherId =/= Id]),
    case Used + Size =< ?MAX_STEP_BYTES of
        true ->
            put(Store, Id, (maps:remove(unresolved, D))#{status => Outcome, result => Result, receipt_ref => Receipt,
                finished_at_unix_ms => loom_clock:now_ms()}),
            case {Outcome, D} of
                {completed, #{cache := #{namespace := Namespace, ttl_ms := Ttl}, input_digest := Digest}} ->
                    loom_step_cache:store(Store, maps:get(scope, Envelope), Namespace, Digest, Result, Ttl,
                        #{workflow_id => maps:get(workflow_id, Envelope), task_id => maps:get(task_id, Envelope), key => Key});
                _ -> ok
            end,
            case D of
                #{circuit_breaker := Breaker} ->
                    #{workflow_id := W, task_id := T} = Envelope,
                    loom_circuit_breaker:called(Options, Store, Breaker, {call, W, T, Key}, Outcome);
                _ -> ok
            end,
            %% The result as a later attempt reads it back: SDKs return this, not
            %% the value they sent, so the first run sees what a replay will
            %% (JSON object keys come back in Loom's order, not the code's).
            {ok, #{state => Outcome, result => Result}};
        false -> err(journal_limit_reached)
    end.

%% Decide whether a lost attempt of a journaled step may be replaced
%% automatically: every open entry must be safe to run again, or a model call the
%% recovery policy lets the replacement repeat within its own budget admission.
recoverable(Options, T, #execution{result = #{intent := Intent}}) ->
    case journaled(Options, Intent) of
        false -> false;
        true ->
            Policy = recovery(Options, Intent),
            lists:all(fun(#journal_entry{data = #{status := S, effect := Effect} = D}) ->
                    S =/= open orelse maps:get(retrying, D, false) =:= true
                        orelse takeover(Effect, Policy) orelse reconcilable(Effect, Policy)
                end, loom_store:journal_entries(loom_services:store(Options), T#task.project_id, T#task.id))
    end;
recoverable(_, _, _) -> false.

%% Authorized read of one step's entries, for the SDK, HTTP and dashboard.
list(Instance, Context, #{workflow_id := WorkflowId, step_id := StepId}) ->
    Options = loom_instance:options(Instance),
    case loom_workflow:lookup(Options, Context, WorkflowId) of
        {ok, P} ->
            case loom_authorization:check(Options, read, Context, #{workflow_id => WorkflowId}) of
                ok ->
                    W = loom_workflow:metadata(P),
                    case maps:find(StepId, maps:get(task_ids, W)) of
                        {ok, TaskId} ->
                            Rows = loom_store:journal_entries(loom_services:store(Options), WorkflowId, TaskId),
                            {ok, #{schema_version => 1, workflow_id => WorkflowId, step_id => StepId,
                                entries => [projection(R) || R <- Rows]}};
                        error -> err(not_found)
                    end;
                Error -> Error
            end;
        Error -> Error
    end;
list(_, _, _) -> err(invalid_request).

projection(#journal_entry{data = D}) ->
    maps:with([key, kind, effect, status, attempt_id, generation, began_at_unix_ms,
        finished_at_unix_ms, result, receipt_ref, reused_count, deadline_unix_ms, signal_name, wait_outcome,
        response, responded_at_unix_ms, rewound_from, limiter, limit_key, units, granted, settled_units, cached_from,
        store, memory_key,
        circuit_breaker, compensate, tries, last_error, retry_at_unix_ms, retry_of], D).

%% The attempt must be the step's live running attempt under an active run.
current(Store, Options, #{workflow_id := W, task_id := T, attempt_id := A, generation := G} = Envelope) ->
    case {journaled(Options, Envelope), loom_store:get(Store, executions, A), loom_store:get(Store, projects, W)} of
        {true, {ok, E = #execution{project_id = W, task_id = T, status = running, attempt = G}}, {ok, #project{status = active}}} ->
            {ok, E};
        {false, _, _} -> err(journal_not_enabled);
        _ -> err(attempt_not_running)
    end;
current(_, _, _) -> err(invalid_request).

journaled(Options, #{operation := Name, operation_version := Version}) ->
    maps:get(journaled, loom_operations:find({Name, Version}, Options, #{}), false) =:= true;
journaled(_, _) -> false.

safe(read_only) -> true;
safe(idempotent_mutation) -> true;
safe(_) -> false.

entries(Store, #{workflow_id := W, task_id := T}) -> loom_store:journal_entries(Store, W, T).
id(#{workflow_id := W, task_id := T}, Key) -> {W, T, Key}.
put(Store, Id, D) -> ok = loom_store:put(Store, journal_entries, #journal_entry{id = Id, data = D}).

valid_key(K) -> is_binary(K) andalso byte_size(K) > 0 andalso byte_size(K) =< 256
    andalso unicode:characters_to_binary(K, utf8, utf8) =:= K.

digest(Input) ->
    case bounded(Input) of
        {ok, _} -> loom_protocol:digest(payload, #{schema_version => 1, value => Input});
        Error -> Error
    end.

bounded(Value) ->
    case loom_protocol:digest(payload, #{schema_version => 1, value => Value}) of
        {ok, _} ->
            Size = value_size(Value),
            case Size =< ?MAX_VALUE_BYTES of true -> {ok, Size}; false -> err(journal_value_too_large) end;
        _ -> err(invalid_request)
    end.

value_size(Value) -> iolist_size(json:encode(Value, fun(V, Enc) -> json:encode_value(V, Enc) end)).

err(Code) -> loom_workflow:error_result(Code).
