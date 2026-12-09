%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Step breakpoints: a run pauses by itself when it reaches one, for an operator
%% to look at what it is about to do, then unpause it (it goes on) or rewind it.
%%
%% A breakpoint names a step, and optionally a journal key prefix:
%%
%%   * `#{step_id => S}` pauses the run before operation step S starts an
%%     attempt (loom_scheduler, at admission);
%%   * `#{step_id => S, key_prefix => P}` pauses it when journaled code in step S
%%     begins a call or spawn whose key starts with P (loom_journal), for example
%%     `tool/refund/` before an agent's refund tool runs. The step stops at that
%%     call like at any pause and makes it after the unpause.
%%
%% A breakpoint is used up when it is hit, so the unpaused run goes on; set it
%% again to stop there again. Breakpoints come with the submission
%% (`breakpoints`) or are replaced on a live run (set_breakpoints). A hit is the
%% run's pause (`pause.breakpoint` says which) and its event
%% `workflow_breakpoint_hit`.
-module(loom_breakpoint).
-include_lib("loom_store/include/loom_store.hrl").
-export([current/1, at_step/3, at_call/4, set/2]).

-define(MAX, 16).

%% The breakpoints still set on a run.
current(W) -> maps:get(breakpoints, W, maps:get(breakpoints, maps:get(submission, W, #{}), [])).

%% Inside the caller's transaction, before operation task T starts an attempt:
%% pauses the run and returns `paused` when a breakpoint names its step.
at_step(P, T, Options) ->
    Step = maps:get(id, loom_workflow:step(P, T#task.id)),
    hit(P, Step, none, Options).

%% Inside the journal begin transaction, before journaled call `Key` of task T:
%% {paused, PauseId} when a breakpoint matches, else running.
at_call(P, TaskId, Key, Options) ->
    Step = maps:get(id, loom_workflow:step(P, TaskId)),
    case hit(P, Step, Key, Options) of
        {paused, Id} -> {paused, Id};
        none -> running
    end.

hit(P, Step, Key, Options) ->
    W = loom_workflow:metadata(P),
    Bs = current(W),
    case lists:splitwith(fun(B) -> not matches(B, Step, Key) end, Bs) of
        {_, []} -> none;
        {Before, [B | After]} ->
            Id = <<"breakpoint-", (integer_to_binary(maps:get(revision, W)))/binary>>,
            Hit = case Key of none -> B; _ -> B#{key => Key} end,
            Pause = #{command_id => Id, reason => <<"breakpoint">>, actor_id => <<"loom">>,
                paused_at_unix_ms => loom_clock:now_ms(), breakpoint => Hit},
            Audit = #{<<"step_id">> => Step, <<"key">> => case Key of none -> null; _ -> Key end},
            _ = loom_store:transaction(loom_services:store(Options), fun() ->
                loom_workflow:save(P#project{planning_context = #{workflow =>
                    W#{pause => Pause, breakpoints => Before ++ After}}},
                    maps:get(statuses, W), Options, workflow_breakpoint_hit, Audit, loom_remote:park(P, Options))
            end),
            case Key of none -> paused; _ -> {paused, Id} end
    end.

matches(#{step_id := S} = B, S, Key) ->
    case {maps:get(key_prefix, B, null), Key} of
        {null, none} -> true;
        {Prefix, K} when is_binary(Prefix), is_binary(K) ->
            byte_size(K) >= byte_size(Prefix) andalso binary:part(K, 0, byte_size(Prefix)) =:= Prefix;
        _ -> false
    end;
matches(_, _, _) -> false.

%% The new list for set_breakpoints: each must name a step of the run.
set(P, Bs) ->
    Steps = maps:keys(maps:get(task_ids, loom_workflow:metadata(P))),
    case length(Bs) =< ?MAX andalso lists:all(fun(#{step_id := S}) -> lists:member(S, Steps) end, Bs) of
        true -> {ok, [maps:with([step_id, key_prefix], B) || B <- Bs]};
        false -> loom_workflow:error_result(unknown_step)
    end.
