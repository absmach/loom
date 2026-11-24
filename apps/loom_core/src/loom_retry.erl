%% Automatic retry with bounded exponential backoff after a definite failure.
%% Only a correlated `failed` result is eligible: from a read-only or idempotent
%% operation, or from a billable one whose host registration sets
%% `automatic_retry: true` and whose failed attempt has verified usage under an
%% enabled budget. Uncertain mutations and uncertain, cancelled, denied or limit
%% outcomes never retry here; they keep the explicit inspection/retry contract.
%% Each retry is an ordinary admission: attempt/step limits, budget, capacity
%% and authority are rechecked.
-module(loom_retry).
-include_lib("loom_store/include/loom_store.hrl").
-export([recover_lost/4]).
-export([delay_bounds_valid/1, eligible/1, check_definition/2, decide/5,
    delay/2, delay/3, arm/2, retried/1, projection/1]).

-define(MAX_DELAY_MS, 86400000).

-define(DEFAULT_INITIAL_DELAY_MS, 1000).
-define(DEFAULT_BACKOFF_FACTOR, 2).
-define(DEFAULT_MAX_DELAY_MS, 60000).

delay_bounds_valid(#{initial_delay_ms := Initial, max_delay_ms := Max}) -> Max >= Initial;
delay_bounds_valid(_) -> true.

%% Registration-level eligibility. Billable work needs explicit host consent:
%% only the host knows whether a failed provider call can still charge.
eligible(#{effect := read_only}) -> true;
eligible(#{effect := idempotent_mutation}) -> true;
eligible(#{effect := billable, automatic_retry := true}) -> true;
eligible(_) -> false.

%% Submission-time check against the trusted registry, including child trees.
%% Retry intent on an ineligible operation is rejected rather than silently
%% ignored, so authors learn the policy will never apply.
check_definition(#{on_failure := Handler} = Definition, Registry) when is_map(Registry) ->
    case check_definition(Handler, Registry) of
        ok -> check_definition(maps:remove(on_failure, Definition), Registry);
        Error -> Error
    end;
check_definition(Definition, Registry) when is_map(Registry) ->
    {#{steps := Steps}, _} = loom_loop:expand(Definition),
    lists:foldl(fun
        (_, {error, _} = Error) -> Error;
        (#{kind := Kind, definition := Child}, ok) when Kind =:= child; Kind =:= map -> check_definition(Child, Registry);
        (#{kind := operation, id := Id, spawn := #{definitions := Defs}, operation := N, operation_version := V} = S, ok) ->
            %% Only a journaled operation can start runtime children.
            case maps:get(journaled, maps:get({N, V}, Registry, #{}), false) of
                true ->
                    lists:foldl(fun(#{definition := D}, ok) -> check_definition(D, Registry); (_, Err) -> Err end,
                        check_definition(Definition#{steps => [maps:remove(spawn, S)]}, Registry), Defs);
                false -> {error, #{schema_version => 1, code => invalid_input,
                    path => [steps, Id, spawn], reason => spawn_requires_journal}}
            end;
        (#{kind := operation, id := Id, retry := _, operation := N, operation_version := V}, ok) ->
            case maps:find({N, V}, Registry) of
                {ok, Entry} ->
                    case eligible(Entry) of
                        true -> ok;
                        false -> {error, #{schema_version => 1, code => invalid_input,
                            path => [steps, Id, retry], reason => retry_effect_not_permitted}}
                    end;
                _ -> ok
            end;
        (_, ok) -> ok
    end, ok, Steps);
check_definition(_, _) -> ok.

%% Called by the step owner when a running attempt reports `failed`. Returns
%% the durable retry record, or `final` when the failure must stand.
decide(P, T, E, Result, Options) ->
    Step = loom_workflow:step(P, T#task.id),
    W = loom_workflow:metadata(P),
    Now = erlang:system_time(millisecond),
    Entry = maps:get({maps:get(operation, Step), maps:get(operation_version, Step)},
        maps:get(operations, Options, #{}), #{}),
    case {maps:find(retry, Step), maps:get(intent, E#execution.result, undefined)} of
        {{ok, Policy}, #{effect := Effect}} ->
            Attempt = loom_continuation:attempts_used(P, T, loom_services:store(Options)),
            Delay = delay(Policy, Attempt, maps:get(retry_after_ms, Result, 0)),
            NotBefore = Now + Delay,
            Limits = maps:get(limits, maps:get(definition, W)),
            %% The effect frozen in the attempt intent must still match the
            %% current registration, so a changed host policy cannot widen it.
            Checks = [eligible(Entry), maps:get(effect, Entry, undefined) =:= Effect,
                Effect =/= billable orelse usage_known(E, Options),
                maps:get(retryable, Result, true) =/= false,
                Attempt < maps:get(max_attempts, Policy),
                Attempt < maps:get(max_attempts, Limits),
                NotBefore < maps:get(deadline, W),
                P#project.status =:= active,
                not maps:is_key(stop_target, W)],
            case lists:all(fun(C) -> C end, Checks) of
                true -> {retry, #{not_before_unix_ms => NotBefore, delay_ms => Delay,
                    attempt => Attempt, next_attempt => Attempt + 1,
                    max_attempts => maps:get(max_attempts, Policy)}};
                false -> final
            end;
        _ -> final
    end.

%% A journaled attempt whose worker was lost, with every open entry safe to run
%% again, is replaced immediately: completed entries are reused and nothing that
%% might have happened is repeated. Needs no step retry policy; the per-step
%% attempt limit, deadline and run state still bound it.
recover_lost(P, T, E, Options) ->
    W = loom_workflow:metadata(P),
    Limits = maps:get(limits, maps:get(definition, W)),
    Attempt = loom_continuation:attempts_used(P, T, loom_services:store(Options)),
    Checks = [loom_journal:recoverable(Options, T, E),
        Attempt < maps:get(max_attempts, Limits),
        erlang:system_time(millisecond) < maps:get(deadline, W),
        P#project.status =:= active, not maps:is_key(stop_target, W)],
    case lists:all(fun(C) -> C end, Checks) of
        true -> {retry, #{not_before_unix_ms => erlang:system_time(millisecond), delay_ms => 0,
            attempt => Attempt, next_attempt => Attempt + 1, max_attempts => maps:get(max_attempts, Limits),
            reason => worker_lost}};
        false -> final
    end.

%% A worker's provider hint (for example Retry-After) can lengthen the delay
%% beyond the exponential cap, never shorten it. The deadline check still applies.
delay(Policy, Attempt, RetryAfter) -> min(?MAX_DELAY_MS, max(delay(Policy, Attempt), RetryAfter)).

%% A billable failure may retry only when its cost is settled: verified usage
%% under an admitted budget reservation, with no unsettled or overflowing calls.
%% Unknown usage stays a final failure so retries cannot stack unknown charges.
usage_known(E, Options) ->
    #execution{result = R} = loom_call_usage:finalize(E, loom_services:store(Options)),
    case R of
        #{budget := #{reason := admitted}, budget_usage := N} when is_integer(N) ->
            not maps:is_key(call_liability, R) andalso not maps:is_key(call_usage_overflow, R);
        _ -> false
    end.

%% Attempt N (1-based) waits initial * factor^(N-1), capped at max_delay_ms.
delay(Policy, Attempt) ->
    Initial = maps:get(initial_delay_ms, Policy, ?DEFAULT_INITIAL_DELAY_MS),
    Factor = maps:get(backoff_factor, Policy, ?DEFAULT_BACKOFF_FACTOR),
    Max = maps:get(max_delay_ms, Policy, max(Initial, ?DEFAULT_MAX_DELAY_MS)),
    min(Max, Initial * pow(Factor, max(0, Attempt - 1), Max)).

%% Integer power that stops growing once it passes the cap.
pow(_, 0, _) -> 1;
pow(Factor, N, Cap) ->
    Value = Factor * pow(Factor, N - 1, Cap),
    min(Value, Cap + 1).

%% The not-before instant is durable in the step history, so a restarted owner
%% re-arms the same deadline instead of starting a new backoff.
arm(#task{status = retry_waiting} = T, _Options) ->
    case not_before(T) of
        undefined -> self() ! retry_due;
        NotBefore -> erlang:send_after(max(0, NotBefore - erlang:system_time(millisecond)), self(), retry_due)
    end,
    ok;
arm(_, _) -> ok.

not_before(#task{execution_history = History}) ->
    case [Info || #{automatic_retry := Info} <- History] of
        [] -> undefined;
        Infos -> maps:get(not_before_unix_ms, lists:last(Infos))
    end.

%% A definite failure that an automatic retry replaced. Continuation treats it
%% as settled: no external effect is outstanding for that attempt.
retried(#execution{status = failed, result = #{automatic_retry := _}}) -> true;
retried(_) -> false.

projection(#execution{result = #{automatic_retry := Info}}) ->
    maps:with([not_before_unix_ms, delay_ms, next_attempt, max_attempts, reason], Info);
projection(_) -> null.
