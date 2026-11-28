%% Private discovery projections; they grant no authority and trigger no work.
-module(loom_store_pending).
-include("loom_store.hrl").
-export([retry_at/1, reconciliation/1]).

retry_at(#project{planning_context = #{workflow := #{retry_schedule :=
        #{status := scheduled, not_before_unix_ms := At}}}}) when is_integer(At) -> At;
%% A delayed submission (loom_delay) is due at its start time.
retry_at(#project{status = held, planning_context = #{workflow := #{hold :=
        #{kind := delay, status := held, start_at_unix_ms := At}}}}) when is_integer(At) -> At;
retry_at(_) -> null.
reconciliation(#execution{result = #{reconciliation := #{status := checking, command_id := _}}}) -> true;
reconciliation(_) -> false.
