%% Delivery owner for durable workflow notifications (see loom_notify). It polls
%% pending records, calls the host adapter outside any storage transaction with a
%% bounded timeout, and records the outcome. Delivery is at least once: a crash
%% after the adapter returns but before the record commits redelivers the same
%% notification id. Failures back off exponentially; after max_attempts the
%% record is kept as `failed`. A notification never changes workflow state.
-module(loom_notification_service).
-behaviour(gen_server).
-include_lib("loom_store/include/loom_store.hrl").
-export([start_link/1, start_link/2, status/1, deliver_due/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(BATCH, 32).
-define(MAX_BACKOFF_MS, 300000).

start_link(Options) -> start_link(unregistered, Options).
start_link(unregistered, Options) -> gen_server:start_link(?MODULE, Options, []);
start_link(Name, Options) when is_atom(Name) -> gen_server:start_link({local, Name}, ?MODULE, Options, []).

status(Server) -> gen_server:call(loom_services:resolve(Server), status).

%% Explicit pass for deterministic tests; returns the number of records attempted.
deliver_due(Server) -> gen_server:call(loom_services:resolve(Server), deliver_due, 60000).

init(Options) ->
    State = #{options => Options, delivered => 0, failed => 0, retried => 0, timer => undefined},
    {ok, schedule(0, State)}.

handle_call(status, _, State) ->
    {reply, maps:with([delivered, failed, retried], State), State};
handle_call(deliver_due, _, State) ->
    {Count, Next} = run(State),
    {reply, Count, Next};
handle_call(_, _, State) -> {reply, {error, unknown_call}, State}.

handle_cast(nudge, State) -> {noreply, schedule(0, State)};
handle_cast(_, State) -> {noreply, State}.

handle_info(poll, State) ->
    {_, Next} = run(State#{timer => undefined}),
    {noreply, schedule(poll_ms(Next), Next)};
handle_info(_, State) -> {noreply, State}.

%% One pending timer at a time; a nudge pulls the next poll forward.
schedule(Delay, State = #{timer := Timer}) ->
    case Timer of undefined -> ok; _ -> erlang:cancel_timer(Timer) end,
    State#{timer => erlang:send_after(Delay, self(), poll)}.

run(State) ->
    Options = maps:get(options, State),
    case maps:get(types, Options, []) of
        [] -> {0, State};
        _ ->
            Store = loom_services:store(Options),
            Now = erlang:system_time(millisecond),
            Due = [N || N <- loom_store:pending_notifications(Store, ?BATCH),
                maps:get(next_attempt_unix_ms, N#notification.delivery, 0) =< Now],
            {length(Due), lists:foldl(fun attempt/2, State, Due)}
    end.

attempt(N, State) ->
    Options = maps:get(options, State),
    Adapter = maps:get(adapter, Options, loom_notification_adapter_log),
    Result = call(Adapter, loom_notify:package(N), maps:get(adapter_options, Options, #{}),
        maps:get(timeout_ms, Options, 5000)),
    record(N, Result, State).

%% The adapter runs in its own monitored process so a crash or hang cannot
%% stall the owner beyond the configured timeout.
call(Adapter, Package, AdapterOptions, Timeout) ->
    {Pid, Ref} = spawn_monitor(fun() ->
        exit({result, try Adapter:notify(Package, AdapterOptions) catch Class:Reason -> {crashed, Class, Reason} end})
    end),
    receive
        {'DOWN', Ref, process, Pid, {result, ok}} -> {ok, #{}};
        {'DOWN', Ref, process, Pid, {result, {ok, Delivery}}} when is_map(Delivery) -> {ok, Delivery};
        {'DOWN', Ref, process, Pid, {result, {error, Reason}}} -> {error, reason(Reason)};
        {'DOWN', Ref, process, Pid, {result, {crashed, _, _}}} -> {error, adapter_crashed};
        {'DOWN', Ref, process, Pid, {result, _}} -> {error, invalid_adapter_result};
        {'DOWN', Ref, process, Pid, _} -> {error, adapter_crashed}
    after Timeout ->
        exit(Pid, kill),
        receive {'DOWN', Ref, process, Pid, _} -> ok end,
        {error, adapter_timeout}
    end.

%% Retain a bounded, printable reason only; adapter terms may hold secrets.
reason(R) when is_atom(R) -> R;
reason(R) when is_binary(R), byte_size(R) =< 256 -> R;
reason(_) -> adapter_error.

record(N, Result, State) ->
    Options = maps:get(options, State),
    Store = loom_services:store(Options),
    Max = maps:get(max_attempts, Options, 8),
    Now = erlang:system_time(millisecond),
    Attempts = maps:get(attempts, N#notification.delivery, 0) + 1,
    {Next, Counter} = case Result of
        {ok, Delivery} ->
            {N#notification{status = delivered, delivery = #{attempts => Attempts,
                delivered_at_unix_ms => Now, receipt => maps:with([receipt_ref], Delivery)}}, delivered};
        {error, Reason} when Attempts >= Max ->
            {N#notification{status = failed, delivery = #{attempts => Attempts,
                failed_at_unix_ms => Now, last_error => Reason}}, failed};
        {error, Reason} ->
            Delay = backoff(maps:get(retry_delay_ms, Options, 1000), Attempts),
            {N#notification{delivery = #{attempts => Attempts, next_attempt_unix_ms => Now + Delay,
                last_error => Reason}}, retried}
    end,
    %% Another owner may have settled it meanwhile; never regress a settled record.
    Saved = try loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, notifications, N#notification.id) of
            {ok, #notification{status = pending, delivery = D}} when D =:= N#notification.delivery ->
                ok = loom_store:put(Store, notifications, Next), saved;
            _ -> stale
        end
    end) catch _:_ -> stale end,
    case Saved of
        saved -> State#{Counter := maps:get(Counter, State) + 1};
        stale -> State
    end.

backoff(Base, Attempts) -> min(?MAX_BACKOFF_MS, Base * (1 bsl min(Attempts - 1, 20))).

poll_ms(State) -> maps:get(poll_ms, maps:get(options, State), 1000).
