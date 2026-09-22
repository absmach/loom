%% Normalize operational failures at public boundaries, never inside a retryable
%% transaction. No command is replayed here and no SQL/vendor detail is exposed.
-module(loom_api).
-export([call/1]).

call(Fun) ->
    try Fun()
    catch
        error:{loom_store, query_limit_exceeded} -> loom_workflow:error_result(query_limit_exceeded);
        error:{postgres, commit_unknown} ->
            {error, #{schema_version => 1, code => unavailable, durability => unknown}};
        error:{postgres, Reason}:Stack ->
            case operational(Reason) of
                true -> loom_workflow:error_result(unavailable);
                false -> erlang:raise(error, {postgres, Reason}, Stack)
            end;
        exit:_ -> loom_workflow:error_result(unavailable)
    end.

operational({retry_exhausted, Reason}) -> Reason =:= serialization_failure orelse Reason =:= deadlock;
operational(Reason) -> lists:member(Reason, [owner_lost, stale_owner, postgres_unavailable,
    pool_unavailable, pool_timeout, statement_timeout, lock_timeout, transaction_timeout,
    serialization_failure, deadlock, postgres_error, forbidden]).
