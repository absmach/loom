%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Private discovery projections; they grant no authority and trigger no work.
-module(loom_store_pending).
-include("loom_store.hrl").
-export([retry_at/1, reconciliation/1, delivery_at/1, internal/1]).

retry_at(#project{planning_context = #{workflow := #{retry_schedule :=
        #{status := scheduled, not_before_unix_ms := At}}}}) when is_integer(At) -> At;
%% A delayed submission (loom_delay) is due at its start time.
retry_at(#project{status = held, planning_context = #{workflow := #{hold :=
        #{kind := delay, status := held, start_at_unix_ms := At}}}}) when is_integer(At) -> At;
retry_at(_) -> null.
reconciliation(#execution{result = #{reconciliation := #{status := checking, command_id := _}}}) -> true;
reconciliation(_) -> false.

%% When an undelivered notification is next due: first when it was recorded.
delivery_at(#notification{status = pending, delivery = D, at = At}) ->
    max(maps:get(next_attempt_unix_ms, D, 0), case At of _ when is_integer(At) -> At; _ -> 0 end);
delivery_at(_) -> null.
%% Loom's own work, started by the delivery: it never reaches the host's adapter.
internal(#notification{type = T}) -> lists:member(T, [run_failure_handler, run_compensation, run_children_stop]).
