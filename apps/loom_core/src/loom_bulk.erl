%% Bounded, explicit fan-out through existing cancellation commands. No scheduler,
%% filter expansion or automatic restart dispatch. Receipts bridge interrupted calls.
-module(loom_bulk).
-include_lib("loom_store/include/loom_store.hrl").
-export([cancel/3, result/3]).

cancel(Instance, Context, Command0) ->
    case loom_workflow:boundary(bulk_cancel, Context, Command0) of
        ok ->
            Command = Command0#{targets => lists:sort(maps:get(targets, Command0))},
            Options = loom_instance:options(Instance),
            case loom_authorization:check(Options, bulk_cancel, Context, Command) of
                ok ->
                    Store = loom_services:store(Options),
                    case bind(Store, Context, Command) of
                        {ok, Batch} -> drive(Instance, Options, Context, Batch);
                        Error -> Error
                    end;
                Error -> Error
            end;
        Error -> Error
    end.

result(Instance, Context, Query) ->
    case loom_workflow:boundary(bulk_result, Context, Query) of
        ok ->
            Options = loom_instance:options(Instance),
            case loom_authorization:check(Options, read_bulk, Context, Query) of
                ok ->
                    Store = loom_services:store(Options),
                    case loom_store:get(Store, bulk_commands, key(Context, maps:get(command_id, Query))) of
                        {ok, Batch = #bulk_command{data = #{version := 1} = Data}} ->
                            case maps:get(actor_id, Data) =:= actor(Context) of
                                true -> view(Options, Context, Batch);
                                false -> loom_workflow:error_result(not_found)
                            end;
                        {ok, _} -> loom_workflow:error_result(unsupported_bulk_version);
                        _ -> loom_workflow:error_result(not_found)
                    end;
                Error -> Error
            end;
        Error -> Error
    end.

bind(Store, Context, Command) ->
    Id = key(Context, maps:get(command_id, Command)),
    {ok, Digest} = loom_protocol:digest(bulk_cancel, Command), Actor = actor(Context),
    loom_store:transaction(Store, fun() ->
        case loom_store:get(Store, bulk_commands, Id) of
            {ok, B = #bulk_command{data = #{version := 1, digest := Digest, actor_id := Actor}}} -> {ok, B};
            {ok, #bulk_command{data = #{version := Version}}} when Version =/= 1 -> loom_workflow:error_result(unsupported_bulk_version);
            {ok, #bulk_command{data = #{actor_id := Actor}}} -> loom_workflow:error_result(idempotency_conflict);
            {ok, _} -> loom_workflow:error_result(forbidden);
            {error, not_found} ->
                At = erlang:system_time(millisecond),
                B = #bulk_command{id = Id, data = #{version => 1, digest => Digest,
                    scope => maps:get(scope, Context), actor_id => Actor, command => Command,
                    created_at => At, updated_at => At, outcomes => #{}}},
                ok = loom_store:put(Store, bulk_commands, B), {ok, B}
        end
    end).

drive(Instance, Options, Context, #bulk_command{id = Id}) ->
    Store = loom_services:store(Options), Lock = {{?MODULE, Store, Id}, self()},
    %% Single local owner is the supported profile. Concurrent callers observe
    %% current progress instead of racing a definitive rejection with dispatch.
    case global:set_lock(Lock, [node()], 0) of
        false -> current_view(Options, Context, Id);
        true ->
            try
                {ok, #bulk_command{data = Data}} = loom_store:get(Store, bulk_commands, Id),
                Command = maps:get(command, Data),
                advance(Instance, Options, Context, Id, Command, maps:get(targets, Command),
                    erlang:monotonic_time(millisecond) + 1000),
                current_view(Options, Context, Id)
            after global:del_lock(Lock, [node()]) end
    end.

advance(_, _, _, _, _, [], _) -> ok;
advance(Instance, Options, Context, Id, Command, [Target | Rest], Deadline) ->
    Store = loom_services:store(Options), Workflow = maps:get(workflow_id, Target),
    {ok, #bulk_command{data = Data}} = loom_store:get(Store, bulk_commands, Id),
    case maps:is_key(Workflow, maps:get(outcomes, Data)) of
        true -> advance(Instance, Options, Context, Id, Command, Rest, Deadline);
        false ->
            case erlang:monotonic_time(millisecond) < Deadline andalso
                loom_authorization:check(Options, bulk_cancel, Context, Command) =:= ok of
                false -> ok;
                true ->
                    Item = Target#{schema_version => 1, command_id => item_id(Id, Workflow),
                        reason => maps:get(reason, Command)},
                    %% Timeouts/exits are not proof that cancellation failed. The
                    %% exact same item ID recovers an already committed receipt.
                    Outcome = try loom_control:cancel(Instance, Context, Item) of
                        {ok, Receipt} -> #{status => accepted, receipt => Receipt};
                        {error, #{code := unavailable}} -> pending;
                        {error, #{code := Code}} -> #{status => rejected, code => Code}
                    catch _:_ -> pending end,
                    case Outcome of
                        pending -> ok;
                        _ ->
                            save(Store, Id, Workflow, Outcome),
                            advance(Instance, Options, Context, Id, Command, Rest, Deadline)
                    end
            end
    end.

save(Store, Id, Workflow, Outcome) ->
    loom_store:transaction(Store, fun() ->
        {ok, B = #bulk_command{data = D}} = loom_store:get(Store, bulk_commands, Id),
        Outcomes = maps:get(outcomes, D),
        ok = loom_store:put(Store, bulk_commands, B#bulk_command{data = D#{
            outcomes => Outcomes#{Workflow => Outcome}, updated_at => erlang:system_time(millisecond)}})
    end).

current_view(Options, Context, Id) ->
    {ok, Batch} = loom_store:get(loom_services:store(Options), bulk_commands, Id),
    view(Options, Context, Batch).

view(Options, Context, #bulk_command{data = D}) ->
    C = maps:get(command, D), Outcomes = maps:get(outcomes, D), Targets = maps:get(targets, C),
    Rows = [maps:merge(T, visible(Options, Context, T,
        maps:get(maps:get(workflow_id, T), Outcomes, #{status => pending}))) || T <- Targets],
    %% Counts describe the currently visible result, not hidden workflow outcomes.
    Counts = maps:from_list([{Status, length([R || #{status := S} = R <- Rows, S =:= Status])}
        || Status <- [accepted, rejected, pending, withheld]]),
    {ok, #{schema_version => 1, command_id => maps:get(command_id, C), operation => cancel,
        status => case map_size(Outcomes) =:= length(Targets) of true -> complete; false -> pending end,
        reason => maps:get(reason, C), created_at_unix_ms => maps:get(created_at, D),
        updated_at_unix_ms => maps:get(updated_at, D), results => Rows, counts => Counts}}.

visible(Options, Context, #{workflow_id := Id}, Outcome) ->
    case loom_workflow:lookup(Options, Context, Id) of
        {ok, _} ->
            case loom_authorization:check(Options, read, Context, #{workflow_id => Id}) of
                ok -> Outcome;
                _ -> #{status => withheld, code => forbidden}
            end;
        _ -> #{status => withheld, code => not_found}
    end.

actor(Context) -> maps:get(id, maps:get(actor, Context)).
key(Context, CommandId) -> hash({maps:get(scope, Context), CommandId}).
item_id(BatchId, WorkflowId) -> <<"bulk-", (hash({BatchId, WorkflowId}))/binary>>.
hash(Value) -> binary:encode_hex(crypto:hash(sha256, term_to_binary(Value, [deterministic])), lowercase).
