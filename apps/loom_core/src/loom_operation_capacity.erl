%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Durable outstanding-operation accounting. The attempt is the reservation:
%% admission and its event commit together; settlement changes the same record.
%% Local process death never releases a dispatched, unresolved operation.
-module(loom_operation_capacity).
-include_lib("loom_store/include/loom_store.hrl").
-export([admit/2, projection/1]).

%% Must run inside the same store transaction that inserts the queued attempt.
%% Reading the scoped execution set also counts attempts admitted before a finite
%% limit was enabled. There is no restart-time counter that can replenish it.
admit(Store, Limit) ->
    Granted = case Limit of
        infinity -> true;
        _ -> loom_store:held_count(Store) < Limit
    end,
    #{reserved => Granted, limit => Limit}.

held(E) -> loom_store_accounting:held(E).

projection(E = #execution{result = Result}) ->
    Admission = maps:get(capacity, Result, #{}),
    {Status, Reason} = case maps:get(reserved, Admission, legacy) of
        false -> {denied, maps:get(reason, Admission, outstanding_limit_reached)};
        _ -> case held(E) of
            true -> {held, unresolved_operation};
            false -> case maps:is_key(capacity, Result) andalso not maps:is_key(intent, Result) of
                true -> {released, not_dispatched};
                false -> {released, settled_operation}
            end
        end
    end,
    #{status => Status, reason => Reason,
        limit_at_admission => case maps:get(limit, Admission, infinity) of infinity -> null; N -> N end}.
