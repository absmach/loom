%% Copyright (c) Abstract Machines
%% SPDX-License-Identifier: Apache-2.0

%% Versioned finite lowering of bounded generate/verify loops. No second executor.
%% The original definition remains immutable evidence; ordinary durable tasks own
%% every dispatched iteration. Satisfied tails have no attempts or reservations.
-module(loom_loop).
-include_lib("loom_store/include/loom_store.hrl").
-export([expand/1, skip/3, envelope/2, status/3]).

expand(#{steps := Steps} = Definition) ->
    {Expanded, Roles} = lists:foldl(fun(S, {Acc, Meta}) ->
        {Parts, More} = step(S), {Acc ++ Parts, maps:merge(Meta, More)}
    end, {[], #{}}, Steps),
    {Definition#{steps => Expanded}, Roles}.

step(#{kind := loop, id := Id, dependencies := Dependencies, generate := Generate,
        verify := Verify, max_iterations := Max, max_no_progress := Stall}) ->
    Parts = lists:append([begin
        GenId = generated(Id, N, generate), VerifyId = verify_id(Id, N, Max),
        Prior = verify_id(Id, N - 1, Max),
        Gen = Generate#{id => GenId, kind => operation,
            dependencies => case N of 1 -> Dependencies; _ -> [Prior] end},
        Guarded = case N of
            1 -> Gen;
            _ -> Gen#{repair => #{group_id => Id, evidence_step => Prior,
                max_repairs => Max - 1, max_no_progress => Stall}}
        end,
        [Guarded, Verify#{id => VerifyId, kind => operation, dependencies => [GenId]}]
    end || N <- lists:seq(1, Max)]),
    Roles = maps:from_list(lists:append([[{generated(Id, N, generate),
        #{loop_id => Id, iteration => N, max_iterations => Max, phase => generate}},
        {verify_id(Id, N, Max), #{loop_id => Id, iteration => N,
            max_iterations => Max, phase => verify}}] || N <- lists:seq(1, Max)])),
    {Parts, Roles};
step(S) -> {[S], #{}}.

verify_id(Id, Max, Max) -> Id;
verify_id(Id, N, _) -> generated(Id, N, verify).
generated(Id, N, Phase) -> <<"@loop/", Id/binary, "/", (integer_to_binary(N))/binary,
    "/", (atom_to_binary(Phase))/binary>>.

skip(P, T, Store) ->
    W = loom_workflow:metadata(P),
    case maps:get(T#task.title, maps:get(loop_steps, W, #{}), none) of
        none -> execute;
        #{phase := generate, iteration := 1} -> execute;
        _ ->
            Deps = T#task.dependencies,
            case Deps of
                [Id] -> case loom_store:get(Store, tasks, Id) of
                    {ok, #task{status = completed, execution_history = H}} -> satisfied(H);
                    _ -> execute
                end;
                _ -> execute
            end
    end.
satisfied(H) ->
    case lists:reverse(H) of
        [#{loop_satisfied := true, operation_result := #{output := Output}} | _] -> {skip, Output};
        [#{repair_decision := #{status := satisfied}, operation_result := #{output := Output}} | _] -> {skip, Output};
        _ -> execute
    end.

envelope(P, T) ->
    case maps:find(T#task.title, maps:get(loop_steps, loom_workflow:metadata(P), #{})) of
        {ok, Role} -> #{loop => Role};
        error -> #{}
    end.

status(completed, #{execution := #execution{result = #{intent := #{loop :=
        #{phase := verify, iteration := N, max_iterations := Max}}}}}, Result) ->
    case Result of
        #{progress := #{decision := satisfied}, receipt_ref := _} -> {completed, satisfied};
        #{progress := #{decision := repair}, receipt_ref := _} when N < Max -> {completed, repair};
        #{progress := #{decision := repair}, receipt_ref := _} -> {failed, loop_limit_reached};
        _ -> {failed, loop_evidence_required}
    end;
status(Status, _, _) -> {Status, not_applicable}.
