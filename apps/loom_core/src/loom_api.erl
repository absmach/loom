%% Normalize operational failures at public boundaries, never inside a retryable
%% transaction. No command is replayed here and no SQL/vendor detail is exposed.
-module(loom_api).
-export([call/1, command/1]).

call(Fun) -> boundary(Fun, read).

%% A service exit or call timeout does not prove rollback. This applies to all
%% stores: the durable receipt may precede the service's reply to its caller.
command(Fun) -> boundary(Fun, command).

boundary(Fun, Mode) ->
    try Fun()
    catch
        error:{loom_lifecycle, Code} -> loom_workflow:error_result(Code);
        error:{loom_store, query_limit_exceeded} -> loom_workflow:error_result(query_limit_exceeded);
        error:{postgres, commit_unknown} ->
            {error, #{schema_version => 1, code => unavailable, durability => unknown}};
        error:{postgres, Reason}:Stack ->
            case operational(Reason) of
                true when Mode =:= command ->
                    %% A command can have several commits (or a post-commit
                    %% sync/read). An operational error cannot prove rollback
                    %% of the whole command even when this transaction aborted.
                    {error, #{schema_version => 1, code => unavailable, durability => unknown}};
                true -> loom_workflow:error_result(unavailable);
                false -> erlang:raise(error, {postgres, Reason}, Stack)
            end;
        exit:_ when Mode =:= command ->
            {error, #{schema_version => 1, code => unavailable, durability => unknown}};
        exit:_ -> loom_workflow:error_result(unavailable)
    end.

operational({retry_exhausted, Reason}) -> Reason =:= serialization_failure orelse Reason =:= deadlock;
operational(Reason) -> lists:member(Reason, [owner_lost, stale_owner, postgres_unavailable,
    pool_unavailable, pool_timeout, statement_timeout, lock_timeout, transaction_timeout,
    serialization_failure, deadlock, postgres_error, forbidden]).
