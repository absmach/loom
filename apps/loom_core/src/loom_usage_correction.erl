%% Accounting-only adjustments. Preserve the original settlement and all effect
%% evidence; authorize outside retryable transactions, then compare the snapshot.
-module(loom_usage_correction).
-include_lib("loom_store/include/loom_store.hrl").
-export([command/3]).

command(Options, Context, Command) ->
    Store = loom_services:store(Options),
    case loom_workflow:lookup(Options, Context, maps:get(workflow_id, Command)) of
        {ok, P} ->
            case attempt(Store, P, Command) of
                {ok, E = #execution{result = #{budget := #{reason := admitted}, intent := Envelope,
                        budget_usage := Original, budget_receipt := Receipt}}} ->
                    %% Stable on replay even after later corrections. The expected
                    %% previous amount is checked under the same lock as admission.
                    Resource = #{workflow_id => P#project.id, command => Command, envelope => Envelope,
                        original_usage_microunits => Original, original_receipt_ref => Receipt},
                    case loom_authorization:check(Options, correct_usage, Context, Resource) of
                        ok -> apply_command(Store, P, E, Options, Context, Command);
                        Error -> Error
                    end;
                _ -> err(usage_not_settled)
            end;
        Error -> Error
    end.

attempt(Store, P, Command) ->
    TaskId = maps:get(maps:get(step_id, Command), maps:get(task_ids, loom_workflow:metadata(P)), undefined),
    case loom_store:get(Store, executions, maps:get(attempt_id, Command)) of
        {ok, E = #execution{project_id = Id, task_id = TaskId}} when Id =:= P#project.id -> {ok, E};
        _ -> err(usage_not_settled)
    end.

apply_command(Store, P, E, Options, Context, Command) ->
    {ok, Digest} = loom_protocol:digest(correct_usage, Command),
    loom_store:transaction(Store, fun() ->
        {ok, Current} = loom_store:get(Store, projects, P#project.id),
        W = loom_workflow:metadata(Current),
        case maps:find(maps:get(command_id, Command), maps:get(commands, W)) of
            {ok, #{digest := Digest, reply := Reply}} -> {ok, Reply};
            {ok, _} -> err(idempotency_conflict);
            error ->
                case {maps:get(expected_revision, Command) =:= maps:get(revision, W), attempt(Store, Current, Command)} of
                    {false, _} -> err(stale_revision);
                    {true, {ok, E}} -> check_and_commit(Store, Current, E, Options, Context, Command, Digest);
                    _ -> err(stale_usage)
                end
        end
    end).

check_and_commit(Store, P, E, Options, Context, Command, Digest) ->
    R = E#execution.result, History = maps:get(budget_corrections, R, []),
    Ref = maps:get(receipt_ref, Command),
    UsedReceipt = lists:any(fun(#execution{result = Other}) ->
        lists:any(fun(C) -> maps:get(receipt_ref, C) =:= Ref end, maps:get(budget_corrections, Other, []))
    end, loom_store:list(Store, executions)),
    case {loom_budget:effective_usage(R) =:= maps:get(expected_usage_microunits, Command),
            length(History) < 32, UsedReceipt orelse Ref =:= maps:get(budget_receipt, R)} of
        {false, _, _} -> err(stale_usage);
        {_, false, _} -> err(usage_correction_limit_reached);
        {_, _, true} -> err(usage_receipt_conflict);
        _ -> commit(P, E, History, Options, Context, Command, Digest)
    end.

commit(P, E, History, Options, Context, Command, Digest) ->
    W = loom_workflow:metadata(P), Id = maps:get(command_id, Command),
    Actor = maps:get(id, maps:get(actor, Context)), Now = erlang:system_time(millisecond),
    Correction = Command#{actor_id => Actor, corrected_at => Now},
    Reply = #{schema_version => 1, workflow_id => P#project.id, command_id => Id, accepted => true,
        attempt_id => E#execution.id, usage_microunits => maps:get(usage_microunits, Command),
        correction_count => length(History) + 1},
    Commands = (maps:get(commands, W))#{Id => #{digest => Digest, reply => Reply}},
    Next = P#project{planning_context = #{workflow => W#{commands => Commands}}},
    NextE = E#execution{result = (E#execution.result)#{budget_corrections => History ++ [Correction]}},
    loom_workflow:save(Next, maps:get(statuses, W), Options, operation_usage_corrected,
        #{<<"actor_id">> => Actor, <<"command_id">> => Id, <<"attempt_id">> => E#execution.id,
            <<"step_id">> => maps:get(step_id, Command), <<"expected_revision">> => maps:get(expected_revision, Command),
            <<"previous_usage_microunits">> => maps:get(expected_usage_microunits, Command),
            <<"usage_microunits">> => maps:get(usage_microunits, Command), <<"correction_count">> => length(History) + 1},
        [{executions, NextE}]),
    {ok, Reply}.

err(Code) -> loom_workflow:error_result(Code).
