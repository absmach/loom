%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Exact internal accounting semantics shared by store projections and engine.
%% Unknown history is never treated as zero when deciding admission.
-module(loom_store_accounting).
-include("loom_store.hrl").
-export([charge/1, held/1, effective_usage/1, correction_refs/1, pool_name/1, pool_pending/1, pool_held/1]).

charge(#execution{result = #{budget := #{reason := Reason}}}) when Reason =/= admitted -> 0;
charge(#execution{result = #{capacity := #{reserved := false}}}) -> 0;
charge(#execution{result = #{call_usage_overflow := true}}) -> unknown;
charge(#execution{result = #{budget_usage := _} = R}) -> effective_usage(R);
charge(#execution{result = #{call_liability := N}}) -> N;
charge(E = #execution{result = #{budget := #{reserved_microunits := Reserved}}}) ->
    case undispatched(E) of true -> 0; false -> Reserved end;
charge(E) -> case undispatched(E) of true -> 0; false -> unknown end.

undispatched(#execution{status = Status, result = R}) ->
    not lists:member(Status, [queued, running]) andalso
        maps:is_key(capacity, R) andalso not maps:is_key(intent, R).

held(#execution{result = #{capacity := #{reserved := false}}}) -> false;
held(#execution{status = Status}) when Status =:= queued; Status =:= running -> true;
%% Inspection found the attempt safe to repeat (loom_continuation:certificate/1):
%% its effect no longer matters, whether or not it is ever retried, so it is no
%% longer unresolved work. Without this a run cancelled (or failed) after such a
%% check kept the slot for good. The result stays while the attempt is checked again.
held(#execution{status = uncertain, result = #{reconciliation := #{outcome := safely_retryable},
        operation_result := #{outcome := safely_retryable, receipt_ref := _}}}) -> false;
held(#execution{status = uncertain, result = #{intent := _}}) -> true;
held(#execution{status = uncertain, result = #{capacity := #{reserved := true}}}) -> false;
%% A legacy uncertain record without dispatch evidence cannot prove no work ran.
held(#execution{status = uncertain}) -> true;
held(_) -> false.

effective_usage(R) ->
    case maps:get(budget_corrections, R, []) of
        [] -> maps:get(budget_usage, R, null);
        Corrections -> maps:get(usage_microunits, lists:last(Corrections))
    end.

correction_refs(#execution{result = R}) ->
    lists:usort([maps:get(receipt_ref, C) || C <- maps:get(budget_corrections, R, [])]).

pool_name(#execution{result=R})->maps:get(pool,R,null).
pool_pending(#execution{status=running,result=#{intent:=_,remote_worker:=#{state:=queued}}})->true;
pool_pending(_)->false.
pool_held(E=#execution{result=R})->
    Remote=maps:get(remote_worker,R,#{}),
    maps:get(pool_granted,Remote,false) andalso
        (held(E) orelse case maps:get(runtime_session,Remote,none) of
            none->false;#{state:=stopped}->false;_->true end).
