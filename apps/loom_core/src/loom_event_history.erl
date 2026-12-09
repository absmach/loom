%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Optional count retention for the event stream, never recovery/accounting data.
%% Called inside the workflow transition transaction; floor and deletion commit
%% with the new revision/event. Existing workflows keep their persisted policy.
-module(loom_event_history).
-include_lib("loom_store/include/loom_store.hrl").
-export([advance/4, projection/1, check_cursor/3]).

advance(Store, Id, #{event_history_limit := Limit} = W, Revision) when is_integer(Limit) ->
    Previous = maps:get(event_history_floor, W, 0), Floor = max(Previous, Revision - Limit),
    Retained = case Floor > Previous of
        true -> lists:foldl(fun
            (E = #event{id = EventId, payload = #{workflow_revision := R}}, Acc) when R =< Floor ->
                %% A command's authorization/audit evidence must outlive the
                %% query stream. Keep it with its idempotency receipt before
                %% pruning the public event; this is not receipt eviction.
                Next = retain_audit(E, Acc),
                loom_store:delete(Store, events, EventId), Next;
            (_, Acc) -> Acc
        end, W, loom_store:list_events(Store, Id));
        false -> W
    end,
    Retained#{event_history_floor => Floor};
advance(_, _, W, _) -> W.

retain_audit(#event{type = Type, at = At, payload = #{workflow_revision := R,
        data := #{<<"command_id">> := Id} = Data}}, W) ->
    Commands = maps:get(commands, W),
    case maps:find(Id, Commands) of
        {ok, Receipt} ->
            Audit = #{sequence => R, type => Type, at_unix_ms => At, data => Data},
            W#{commands => Commands#{Id => Receipt#{audit => maps:get(audit, Receipt, []) ++ [Audit]}}};
        error -> W
    end;
retain_audit(_, W) -> W.

projection(W) ->
    Floor = maps:get(event_history_floor, W, 0),
    #{limit => case maps:get(event_history_limit, W, undefined) of undefined -> null; N -> N end,
        oldest_cursor => Floor, latest_cursor => maps:get(revision, W),
        first_available_sequence => Floor + 1, truncated => Floor > 0}.

check_cursor(W, Id, After) ->
    Floor = maps:get(event_history_floor, W, 0), Latest = maps:get(revision, W),
    case {After < Floor, After > Latest} of
        {false, false} -> ok;
        {Expired, _} ->
            Code = case Expired of true -> cursor_expired; false -> cursor_ahead end,
            {error, #{schema_version => 1, code => Code, workflow_id => Id,
                oldest_cursor => Floor, latest_cursor => Latest}}
    end.
