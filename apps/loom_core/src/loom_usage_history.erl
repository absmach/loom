%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Durable public accounting evidence. Never expose private receipt references,
%% free-form correction reasons, operation receipts or authority material.
-module(loom_usage_history).
-include_lib("loom_store/include/loom_store.hrl").
-export([projection/1]).

projection(#execution{result = R}) ->
    Original = maps:get(budget_usage, R, null),
    History = maps:get(budget_corrections, R, []),
    Base = #{status => case Original of null -> unsettled; _ -> settled end,
        original_usage_microunits => Original, effective_usage_microunits => loom_budget:effective_usage(R),
        original_receipt_fingerprint => fingerprint(maps:get(budget_receipt, R, undefined)),
        correction_limit => 32, corrections => []},
    case length(History) =< 32 of
        false -> Base#{status => history_limit_exceeded};
        true -> Base#{corrections => [correction(C, N) || {C, N} <- lists:zip(History, lists:seq(1, length(History)))]}
    end.

correction(C, N) ->
    #{number => N, command_id => maps:get(command_id, C, null),
        actor_id => maps:get(actor_id, C, null), corrected_at_unix_ms => maps:get(corrected_at, C, null),
        previous_usage_microunits => maps:get(expected_usage_microunits, C, null),
        usage_microunits => maps:get(usage_microunits, C, null),
        receipt_fingerprint => fingerprint(maps:get(receipt_ref, C, undefined))}.

fingerprint(undefined) -> null;
fingerprint(Ref) -> binary:encode_hex(crypto:hash(sha256, Ref), lowercase).
