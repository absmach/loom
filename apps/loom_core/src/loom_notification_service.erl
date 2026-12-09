%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Delivery owner for durable workflow notifications (see loom_notify). It polls
%% pending records, calls the host adapter outside any storage transaction with a
%% bounded timeout, and records the outcome. Delivery is at least once: a crash
%% after the adapter returns but before the record commits redelivers the same
%% notification id. Failures back off exponentially; after max_attempts the
%% record is kept as `failed`. A notification never changes workflow state.
%%
%% Loom's own records start a failure handler or a compensation run, or stop the
%% children of a run that ended. They share
%% the queue but not its fate: they go first, again after each call to the
%% adapter (so one waits for at most one slow call), and are retried until they
%% succeed, whatever max_attempts says. Given up on, work would stay undone.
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
    State = #{options => Options, delivered => 0, failed => 0, retried => 0, timer => undefined,
        stall_checked => 0},
    {ok, schedule(0, State)}.

handle_call(status, _, State) ->
    {reply, maps:with([delivered, failed, retried], State), State};
handle_call(deliver_due, _, State) ->
    {Count, Next} = due(stalls(State)),
    {reply, Count, Next};
handle_call(_, _, State) -> {reply, {error, unknown_call}, State}.

handle_cast(nudge, State) -> {noreply, schedule(0, State)};
handle_cast(_, State) -> {noreply, State}.

handle_info(poll, State = #{delivered := Before}) ->
    {_, Next = #{delivered := After}} = due(stalls(memory(State#{timer => undefined}))),
    %% A full batch went out: more may be due already.
    Delay = case After - Before >= ?BATCH of true -> 0; false -> poll_ms(Next) end,
    {noreply, schedule(Delay, Next)};
handle_info(_, State) -> {noreply, State}.

%% One pending timer at a time; a nudge pulls the next poll forward.
schedule(Delay, State = #{timer := Timer}) ->
    case Timer of undefined -> ok; _ -> erlang:cancel_timer(Timer) end,
    State#{timer => erlang:send_after(Delay, self(), poll)}.

%% Durable memory past its deadline (loom_memory) is swept once a minute, and again
%% at the next poll while a whole batch was due: otherwise a store whose keys
%% expire faster than a batch a minute would fill up with expired ones.
memory(State = #{options := Options}) ->
    Now = loom_clock:now_ms(),
    case Now - maps:get(memory_swept, State, 0) >= 60000 andalso maps:is_key(project_options, Options) of
        true ->
            Full = loom_memory:sweep_batch(),
            case try loom_memory:sweep(maps:get(project_options, Options)) catch _:_ -> 0 end of
                Swept when Swept >= Full -> State;
                _ -> State#{memory_swept => Now}
            end;
        false -> State
    end.

%% Stalled runs (loom_stall) are checked every `check_ms` when run_stalled is wanted.
stalls(State = #{options := #{stalled := Stalled, types := Types} = Options, stall_checked := Last}) ->
    Now = loom_clock:now_ms(),
    case lists:member(run_stalled, Types) andalso Now - Last >= maps:get(check_ms, Stalled, 60000) of
        true ->
            %% A failed check is retried at the next interval; delivery goes on.
            _ = try loom_stall:check(Options) catch _:_ -> 0 end,
            State#{stall_checked => Now};
        false -> State
    end;
stalls(State) -> State.

%% A store that sheds this round leaves the notifications pending for the next.
due(State) -> loom_api:background(fun() -> run(State) end, {0, State}).

run(State) ->
    Options = maps:get(options, State),
    %% Failure handlers are delivered even when the host configured no types.
    case maps:get(types, Options, []) =:= [] andalso not maps:is_key(project_options, Options) of
        true -> {0, State};
        false ->
            Own = internal({0, State}),
            lists:foldl(fun(N, {Count, S}) -> internal({Count + 1, attempt(N, S)}) end, Own, batch(false, State))
    end.

batch(Internal, #{options := Options}) ->
    loom_store:due_notifications(loom_services:store(Options), Internal, loom_clock:now_ms(), ?BATCH).

internal({Count, State = #{options := #{project_options := Options}}}) ->
    lists:foldl(fun(N, {C, S}) -> {C + 1, record(N, start(N, Options), S)} end, {Count, State}, batch(true, State));
internal(Passed) -> Passed.

%% One that cannot start must not stop the others, or the instance. What the store
%% raises is for loom_api:background/2 and the owner guard.
start(#notification{id = Id, type = Type, project_id = Run} = N, Options) ->
    Result = try
        case Type of
            run_failure_handler -> failure_handler(N, Options);
            run_compensation -> loom_saga:start(N, Options);
            run_children_stop -> loom_children:stop_left(N, Options)
        end
    catch
        error:{postgres, _} = Reason:Stack -> erlang:raise(error, Reason, Stack);
        Class:_:Stack ->
            logger:error("loom: ~ts (~ts of run ~ts) crashed (~ts): ~tp", [Id, Type, Run, Class, Stack]),
            {error, start_crashed}
    end,
    case Result of
        {error, Code} -> logger:warning("loom: ~ts of run ~ts failed (~tp); it will be retried", [Type, Run, Code]);
        _ -> ok
    end,
    Result.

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

%% Start the failed run's `on_failure` handler as its owner, with an identity
%% derived from the failed run, so redelivery never starts a second handler. One
%% denied by the budget or a capacity limit is suspended for an operator, as an
%% undo is (loom_saga), unless its definition chose: failing would lose it.
failure_handler(#notification{project_id = Id}, Options) ->
    Store = loom_services:store(Options),
    case loom_store:get(Store, projects, Id) of
        {ok, P} ->
            W = loom_workflow:metadata(P),
            Statuses = maps:get(statuses, W),
            Tasks = loom_store:workflow_records(Store, tasks, Id),
            Steps = fun(Status) -> [#{<<"step_id">> => T#task.title, <<"output">> => loom_workflow:output(T)}
                || T = #task{} <- lists:keysort(#task.title, Tasks), maps:get(T#task.id, Statuses, none) =:= Status] end,
            Failed = Steps(failed),
            CommandId = <<"on-failure-", (binary:encode_hex(crypto:hash(sha256, term_to_binary(Id)), lowercase))/binary>>,
            Definition = maps:get(definition, W),
            Command = #{schema_version => 1, command_id => CommandId, host_run_id => CommandId,
                definition => maps:merge(#{admission_policy => suspend}, maps:get(on_failure, Definition)),
                input => #{<<"failed_run">> => #{<<"workflow_id">> => Id, <<"name">> => maps:get(name, Definition),
                    <<"host_run_id">> => maps:get(host_run_id, maps:get(submission, W)),
                    <<"input">> => maps:get(input, maps:get(submission, W)), <<"failed_steps">> => Failed,
                    <<"completed_steps">> => Steps(completed)}}},
            {loom_service, Registry, _} = maps:get(job_sup, Options),
            case loom_control:submit_scheduled(Registry, Options#{handles_failure_of => Id}, maps:get(context, W), Command) of
                {ok, #{workflow_id := Handler}} -> {ok, #{receipt_ref => Handler}};
                {error, #{code := Code}} -> {error, Code}
            end;
        _ -> {error, run_not_found}
    end.

%% Retain a bounded, printable reason only; adapter terms may hold secrets.
reason(R) when is_atom(R) -> R;
reason(R) when is_binary(R), byte_size(R) =< 256 -> R;
reason(_) -> adapter_error.

record(N, Result, State) ->
    Options = maps:get(options, State),
    Store = loom_services:store(Options),
    %% Loom's own work ends only when it starts, or when its run is gone.
    Max = case {loom_store_pending:internal(N), Result} of
        {true, {error, run_not_found}} -> 0;
        {true, _} -> infinity;
        {false, _} -> maps:get(max_attempts, Options, 8)
    end,
    Now = loom_clock:now_ms(),
    Attempts = maps:get(attempts, N#notification.delivery, 0) + 1,
    {Next, Counter} = case Result of
        {ok, Delivery} ->
            {N#notification{status = delivered, delivery = #{attempts => Attempts,
                delivered_at_unix_ms => Now, receipt => maps:with([receipt_ref], Delivery)}}, delivered};
        {error, Reason} when Attempts >= Max ->
            {N#notification{status = failed, delivery = #{attempts => Attempts,
                failed_at_unix_ms => Now, last_error => Reason}}, failed};
        {error, Reason} ->
            Base = case Max of
                infinity -> max(10, maps:get(retry_delay_ms, Options, 1000));
                _ -> maps:get(retry_delay_ms, Options, 1000)
            end,
            Delay = backoff(Base, Attempts),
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
