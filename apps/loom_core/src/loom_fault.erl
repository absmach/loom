%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Fault injection for tests (the failure test kit). An instance started with
%% `fault_injection => true` accepts faults that make the engine behave as if
%% the failure happened at an exact point, for embedded and remote workers in
%% every SDK alike. Faults never fire on an instance without the option.
%%
%% Faults (atom keys; `times` defaults to 1, `attempt` to 1; `workflow_id` and
%% `step` narrow where they apply):
%%
%%   * `#{kind => crash, key => K, at => before_call | after_call | after_commit}`
%%     kills the attempt at journaled call K: before its effect runs, after the
%%     effect ran but before its result is recorded (the result is lost), or
%%     after the result is recorded but before the worker hears back. An
%%     embedded attempt's process exits; a remote attempt loses its lease and
%%     its worker is told `lease_expired`, as if it had died.
%%   * `#{kind => outcome, step => S, outcome => uncertain | failed}` replaces
%%     the attempt's reported outcome: `uncertain` as if its result was lost
%%     after the work happened, `failed` as a retryable failure.
%%   * `#{kind => lose_lease, step => S}`: a remote attempt's lease expires as
%%     soon as its worker starts it; the worker keeps running as a zombie whose
%%     later calls are refused.
%%   * `#{kind => partition, duration_ms => D}`: every remote worker request
%%     fails with `unavailable` for D ms of the Loom clock (virtual in tests).
%%
%% Each fault records how many times it fired; `list/1` reports them.
-module(loom_fault).
-include_lib("loom_store/include/loom_store.hrl").
-export([inject/2, clear/1, list/1, enabled/1, hit/3, partitioned/1, crash/3]).
-ifdef(TEST).
-export([fire/1, table/0]).
-endif.

-define(TABLE, loom_faults).

enabled(Options) -> maps:get(fault_injection, Options, false) =:= true.

inject(Instance, Fault) ->
    Options = loom_instance:options(Instance),
    case {enabled(Options), valid(Fault)} of
        {false, _} -> loom_workflow:error_result(fault_injection_disabled);
        {true, false} -> loom_workflow:error_result(invalid_fault);
        {true, true} ->
            table(),
            Id = erlang:unique_integer([positive, monotonic]),
            Full = maps:merge(#{times => 1, attempt => 1}, Fault),
            Stored = case Full of
                #{kind := partition, duration_ms := D} -> Full#{until_unix_ms => loom_clock:now_ms() + D};
                _ -> Full
            end,
            true = ets:insert(?TABLE, {{maps:get(instance_id, Options), Id}, Stored, 0}),
            {ok, #{fault_id => Id}}
    end.

clear(Instance) ->
    Options = loom_instance:options(Instance),
    table(),
    ets:match_delete(?TABLE, {{maps:get(instance_id, Options), '_'}, '_', '_'}),
    ok.

list(Instance) ->
    Options = loom_instance:options(Instance),
    table(),
    {ok, [Fault#{fault_id => Id, fired => Fired}
        || {{_, Id}, Fault, Fired} <- lists:sort(ets:match_object(?TABLE, {{maps:get(instance_id, Options), '_'}, '_', '_'}))]}.

valid(#{kind := crash, key := K, at := At} = F) ->
    is_binary(K) andalso lists:member(At, [before_call, after_call, after_commit]) andalso common(F);
valid(#{kind := outcome, step := S, outcome := O} = F) ->
    is_binary(S) andalso lists:member(O, [uncertain, failed]) andalso common(F);
valid(#{kind := lose_lease, step := S} = F) -> is_binary(S) andalso common(F);
valid(#{kind := partition, duration_ms := D}) -> is_integer(D) andalso D > 0;
valid(_) -> false.

common(F) ->
    Known = [kind, key, at, step, outcome, attempt, times, workflow_id],
    lists:all(fun(K) -> lists:member(K, Known) end, maps:keys(F)) andalso
        pos(maps:get(attempt, F, 1)) andalso pos(maps:get(times, F, 1)) andalso
        is_binary(maps:get(step, F, <<>>)) andalso is_binary(maps:get(workflow_id, F, <<>>)).

pos(N) -> is_integer(N) andalso N > 0.

%% Does a fault of `Kind` fire here? `Where` has workflow_id, task_id,
%% generation and, for calls, key and at. Counts the firing.
hit(Options, Kind, Where) ->
    case enabled(Options) andalso ets:whereis(?TABLE) =/= undefined of
        false -> false;
        true ->
            Instance = maps:get(instance_id, Options),
            Candidates = lists:sort(ets:match_object(?TABLE, {{Instance, '_'}, #{kind => Kind}, '_'})),
            Step = step(Options, Where),
            fire([C || {_, F, _} = C <- Candidates, matches(F, Where, Step)])
    end.

fire([]) -> false;
fire([{Key, #{times := Times}, _} | Rest]) ->
    %% A fault cleared since it was read (clear/1 races every check) no longer
    %% fires; a fault check must never fail the engine path that asks.
    try ets:update_counter(?TABLE, Key, {3, 1}) of
        N when N =< Times -> true;
        _ -> fire(Rest)
    catch error:badarg -> fire(Rest)
    end.

matches(F, Where, Step) ->
    Same = fun(Field, Value) -> not maps:is_key(Field, F) orelse maps:get(Field, F) =:= Value end,
    Same(workflow_id, maps:get(workflow_id, Where, undefined)) andalso Same(step, Step)
        andalso Same(key, maps:get(key, Where, undefined)) andalso Same(at, maps:get(at, Where, undefined))
        andalso Same(outcome, maps:get(outcome, Where, undefined))
        andalso maps:get(attempt, F) =:= maps:get(generation, Where, undefined).

step(Options, #{workflow_id := W, task_id := T}) ->
    case loom_store:get(loom_services:store(Options), projects, W) of
        {ok, P} -> case [Id || {Id, Task} <- maps:to_list(maps:get(task_ids, loom_workflow:metadata(P))), Task =:= T] of
            [Id | _] -> Id;
            [] -> undefined
        end;
        _ -> undefined
    end;
step(_, _) -> undefined.

%% Remote worker requests fail while a partition lasts.
partitioned(Options) ->
    case enabled(Options) andalso ets:whereis(?TABLE) =/= undefined of
        false -> false;
        true ->
            Now = loom_clock:now_ms(),
            lists:any(fun({_, #{until_unix_ms := Until}, _}) -> Now < Until end,
                ets:match_object(?TABLE, {{maps:get(instance_id, Options), '_'}, #{kind => partition}, '_'}))
    end.

%% Kill the attempt that is making a journal request: an embedded attempt's
%% process exits; a remote one loses its lease (inside the caller's
%% transaction) and its worker is refused.
crash(Options, Store, #{attempt_id := Attempt}) ->
    case loom_store:get(Store, executions, Attempt) of
        {ok, E = #execution{result = #{remote_worker := R} = Result}} ->
            ok = loom_store:put(Store, executions,
                E#execution{result = Result#{remote_worker => R#{lease_until => loom_clock:now_ms()}}}),
            _ = Options,
            loom_workflow:error_result(lease_expired);
        _ -> exit(loom_fault_crash)
    end.

%% A public table that outlives the test process that first injects a fault.
table() ->
    case ets:whereis(?TABLE) of
        undefined ->
            Parent = self(),
            Pid = spawn(fun() ->
                try ets:new(?TABLE, [named_table, public, set, {write_concurrency, true}]) of
                    _ -> Parent ! {self(), ready}, receive stop -> ok end
                catch error:badarg -> Parent ! {self(), ready}
                end
            end),
            receive {Pid, ready} -> ok after 5000 -> ok end;
        _ -> ok
    end.
