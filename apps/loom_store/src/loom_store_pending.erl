%% Private discovery projections; they grant no authority and trigger no work.
-module(loom_store_pending).
-include("loom_store.hrl").
-export([retry_at/1, reconciliation/1]).

retry_at(#project{planning_context = #{workflow := #{retry_schedule :=
        #{status := scheduled, not_before_unix_ms := At}}}}) when is_integer(At) -> At;
retry_at(_) -> null.
reconciliation(#execution{result = #{reconciliation := #{status := checking, command_id := _}}}) -> true;
reconciliation(_) -> false.
