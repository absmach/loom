%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Queries: read live state from the code of a running step, by name, without
%% changing the run (Temporal's workflow queries). The step registers handlers in
%% code (`ctx.onQuery(name, fn)`); a caller asks; the remote worker holding the
%% attempt picks the query up with a long poll, runs the handler and answers.
%%
%% Nothing about a query is journaled: it reads, it never records. A query is held
%% (as a short-lived record) only until it is answered or its timeout passes, and it
%% reaches only attempts that are running on a remote worker. A run that is paused,
%% queued or finished has no code to ask: read its metadata, stream or projection
%% instead. Workers that do not poll for queries (push functions, older SDKs) let
%% queries time out.
-module(loom_run_query).
-include_lib("loom_store/include/loom_store.hrl").
-export([ask/3, poll/3, answer/3]).

-define(POLL_MS, 50).
-define(WORKER_POLL_MS, 100).
-define(MAX_PENDING, 32).

%% A caller's query: #{workflow_id, name, args, timeout_ms}.
ask(Instance, Context, Query) ->
    case loom_workflow:boundary(run_query, Context, Query) of
        ok ->
            loom_api:call(fun() ->
                Options = loom_instance:options(Instance),
                #{workflow_id := W, name := Name} = Query,
                case loom_workflow:lookup(Options, Context, W) of
                    {ok, _} ->
                        case loom_authorization:check(Options, request, Context, #{workflow_id => W, query => Name}) of
                            ok -> dispatch(Options, Query);
                            Error -> Error
                        end;
                    Error -> Error
                end
            end);
        Error -> Error
    end.

dispatch(Options, #{workflow_id := W, name := Name} = Query) ->
    Store = loom_services:store(Options), Now = now_ms(),
    case running(Store, W, Now) of
        [] -> err(query_unavailable);
        Attempts ->
            Timeout = maps:get(timeout_ms, Query, 5000),
            Id = binary:encode_hex(crypto:strong_rand_bytes(12), lowercase),
            Record = #{version => 1, workflow_id => W, attempts => Attempts, name => Name,
                args => maps:get(args, Query, null), deadline => Now + Timeout, answer => none},
            Tag = make_ref(),
            Janitor = janitor(Store, W, Id, Timeout, Tag),
            Added = loom_store:transaction(Store, fun() ->
                %% Queries past their deadline that nobody forgot: their asker went
                %% away with its instance. An answer not read yet is kept.
                {Kept, Gone} = prune(Store, index(Store, W), Now),
                Live = [Q || Q <- Kept, live(get(Store, {run_query, Q}), Now)],
                case length(Live) >= ?MAX_PENDING of
                    true ->
                        Gone =/= [] andalso put(Store, {run_query_index, W}, #{version => 1, ids => Kept}),
                        err(query_limit_reached);
                    false ->
                        put(Store, {run_query, Id}, Record),
                        put(Store, {run_query_index, W}, #{version => 1, ids => [Id | Kept]}),
                        ok
                end
            end),
            case Added of
                ok ->
                    Reply = await(Store, Id, Now + Timeout),
                    forget(Store, W, Id),
                    Janitor ! {Tag, forgotten},
                    Reply;
                Error -> Janitor ! {Tag, forgotten}, Error
            end
    end.

%% Forgets the query should its asker not: a caller that goes away (a dropped
%% HTTP stream, a killed process) or fails while it waits would leave it kept.
janitor(Store, W, Id, Timeout, Tag) ->
    Asker = self(),
    spawn(fun() ->
        Ref = monitor(process, Asker),
        receive
            {Tag, forgotten} -> ok;
            {'DOWN', Ref, process, _, _} -> quietly_forget(Store, W, Id)
        after Timeout + 5000 -> quietly_forget(Store, W, Id)
        end
    end).

%% A store that is gone (the instance stopped) leaves it to the run's next query.
quietly_forget(Store, W, Id) ->
    try forget(Store, W, Id) catch _:_ -> ok end.

await(Store, Id, Deadline) ->
    case get(Store, {run_query, Id}) of
        #{answer := {ok, Result}, workflow_id := W, name := Name} ->
            {ok, #{schema_version => 1, workflow_id => W, name => Name, result => Result}};
        #{answer := {error, Code}} -> err(Code);
        _ ->
            case now_ms() >= Deadline of
                true -> err(query_timeout);
                false -> timer:sleep(?POLL_MS), await(Store, Id, Deadline)
            end
    end.

%% A worker's long poll: #{attempts => [#{workflow_id, attempt_id, claim_id}], wait_ms}.
%% Returns the unanswered queries for those of its attempts it still holds.
poll(Instance, Context, #{attempts := Attempts} = Command)
        when is_list(Attempts), length(Attempts) >= 1, length(Attempts) =< 64 ->
    loom_api:call(fun() ->
        Options = loom_instance:options(Instance),
        Wait = maps:get(wait_ms, Command, 0),
        case is_integer(Wait) andalso Wait >= 0 andalso Wait =< 20000 of
            false -> err(invalid_request);
            true ->
                %% An attempt that just ended is skipped, so it cannot block the others.
                Held = [A || A <- [identity(I) || I <- Attempts], A =/= error, held(Options, Context, A) =:= ok],
                case Held of
                    [] -> err(forbidden);
                    _ -> wait(loom_services:store(Options), Held, now_ms() + Wait)
                end
        end
    end);
poll(_, _, _) -> err(invalid_request).

wait(Store, Held, Until) ->
    Now = now_ms(),
    Ids = maps:from_list([{A, W} || #{workflow_id := W, attempt_id := A} <- Held]),
    Found = [#{query_id => Q, workflow_id => W, attempt_id => A, name => maps:get(name, R), args => maps:get(args, R)}
        || W <- lists:usort(maps:values(Ids)), Q <- index(Store, W),
           R <- [get(Store, {run_query, Q})], live(R, Now),
           A <- maps:get(attempts, R), maps:get(A, Ids, none) =:= W],
    case {Found, Now >= Until} of
        {[], false} -> timer:sleep(?WORKER_POLL_MS), wait(Store, Held, Until);
        _ -> {ok, #{schema_version => 1, queries => Found}}
    end.

%% A worker's answer: #{workflow_id, attempt_id, claim_id, query_id, result} or
%% with `error` (`unknown_query` or `query_failed`) instead of a result.
answer(Instance, Context, #{query_id := Id} = Command) when is_binary(Id) ->
    loom_api:command(fun() ->
        Options = loom_instance:options(Instance), Store = loom_services:store(Options),
        case identity(Command) of
            error -> err(invalid_request);
            #{workflow_id := W, attempt_id := A} = I ->
                case held(Options, Context, I) of
                    ok ->
                        Answer = case maps:get(error, Command, null) of
                            null -> {ok, maps:get(result, Command, null)};
                            <<"unknown_query">> -> {error, unknown_query};
                            _ -> {error, query_failed}
                        end,
                        loom_store:transaction(Store, fun() ->
                            case get(Store, {run_query, Id}) of
                                #{workflow_id := W, attempts := As} = R ->
                                    %% Answered already, or past its deadline: the
                                    %% asker has its reply.
                                    case {lists:member(A, As), live(R, now_ms())} of
                                        {false, _} -> err(not_found);
                                        {true, true} -> put(Store, {run_query, Id}, R#{answer => Answer}),
                                            {ok, #{schema_version => 1, answered => true}};
                                        {true, false} -> {ok, #{schema_version => 1, answered => false}}
                                    end;
                                _ -> err(not_found)
                            end
                        end);
                    Error -> Error
                end
        end
    end);
answer(_, _, _) -> err(invalid_request).

%% The worker still holds this attempt: its claim, started, within its lease, and
%% with current authority to write the attempt's stream.
held(Options, Context, #{workflow_id := W, attempt_id := A, claim_id := Claim}) ->
    Actor = maps:get(id, maps:get(actor, Context)),
    case loom_workflow:lookup(Options, Context, W) of
        {ok, _} ->
            case loom_store:get(loom_services:store(Options), executions, A) of
                {ok, #execution{project_id = W, status = running,
                        result = #{intent := I, remote_worker := #{state := started, worker_id := Actor,
                            claim_id := Claim, lease_until := Until}}}} ->
                    case now_ms() < Until of
                        true -> loom_authorization:check(Options, worker_stream, Context, I#{query => true});
                        false -> err(lease_expired)
                    end;
                _ -> err(claim_conflict)
            end;
        Error -> Error
    end.

identity(I) when is_map(I) ->
    Get = fun(K) -> maps:get(K, I, maps:get(atom_to_binary(K), I, undefined)) end,
    case [Get(K) || K <- [workflow_id, attempt_id, claim_id]] of
        [W, A, C] when is_binary(W), is_binary(A), is_binary(C) -> #{workflow_id => W, attempt_id => A, claim_id => C};
        _ -> error
    end;
identity(_) -> error.

%% The run's attempts running on a remote worker within their lease.
running(Store, W, Now) ->
    [E#execution.id || E = #execution{status = running, result = #{remote_worker := #{state := started, lease_until := Until}}}
        <- loom_store:workflow_records(Store, executions, W), Now < Until].

forget(Store, W, Id) ->
    loom_store:transaction(Store, fun() ->
        ok = loom_store:delete(Store, capacity_controls, {run_query, Id}),
        {Kept, _} = prune(Store, [Q || Q <- index(Store, W), Q =/= Id], now_ms()),
        case Kept of
            [] -> ok = loom_store:delete(Store, capacity_controls, {run_query_index, W});
            Ids -> put(Store, {run_query_index, W}, #{version => 1, ids => Ids})
        end
    end).

live(#{deadline := D, answer := none}, Now) -> Now < D;
live(_, _) -> false.

%% Deletes the queries of `Ids` past their deadline (and a second for an asker
%% reading its answer late); returns {Kept, Deleted}.
prune(Store, Ids, Now) ->
    {Kept, Gone} = lists:partition(fun(Q) ->
        case get(Store, {run_query, Q}) of
            #{deadline := D} -> Now =< D + 1000;
            _ -> false
        end
    end, Ids),
    [ok = loom_store:delete(Store, capacity_controls, {run_query, Q}) || Q <- Gone],
    {Kept, Gone}.

index(Store, W) ->
    case get(Store, {run_query_index, W}) of
        #{ids := Ids} -> Ids;
        _ -> []
    end.

get(Store, Id) ->
    case loom_store:get(Store, capacity_controls, Id) of
        {ok, #capacity_control{data = D}} -> D;
        _ -> undefined
    end.

put(Store, Id, Data) -> ok = loom_store:put(Store, capacity_controls, #capacity_control{id = Id, data = Data}).

now_ms() -> loom_clock:now_ms().
err(Code) -> loom_workflow:error_result(Code).
