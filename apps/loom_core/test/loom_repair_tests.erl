-module(loom_repair_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").
-export([execute/2, inspect/2, authorize/4]).

repair_outcomes_test_() -> {timeout, 30, fun() ->
    lists:foreach(fun(Storage) -> with_store(Storage, fun() -> with_instance(Storage, fun(I, _) ->
        Cases = [{[{a,x},{a,y}], 3, 1, repeated_candidate, 1},
            {[{a,x},{b,x}], 3, 1, no_progress, 1},
            {[{a,x},{b,y},{a,z}], 3, 1, repeated_candidate, 2},
            {[{a,x},{b,y}], 1, 1, repair_limit_reached, 1},
            {[{a,x},{b,y},{c,z}], 3, 1, completed, 3},
            {[{a,x},{b,x},{c,y}], 3, 2, completed, 3}],
        lists:foreach(fun({Pairs, Limit, Stalls, Reason, Count}) ->
            D = definition(Pairs, Limit, Stalls), {Id, _} = submit(I, D),
            S = await_status(I, Id, case Reason of completed -> completed; _ -> failed end),
            Repairs = [T || T <- maps:get(steps, S), maps:is_key(repair, T)],
            ?assertEqual(Count, lists:sum([maps:get(attempt_count, T) || T <- Repairs])),
            case Reason of
                completed -> ?assertEqual([1,2,3], [maps:get(repairs_used, maps:get(repair, T)) || T <- Repairs]);
                _ -> ?assertMatch(#{status := blocked, reason := Reason, repairs_used := Count},
                    maps:get(repair, lists:nth(Count + 1, Repairs)))
            end,
            ?assertEqual(nomatch, binary:match(term_to_binary(S), <<"verified-progress">>)),
            {ok, Page} = loom_query:events(I, context(), #{schema_version => 1, workflow_id => Id, after_sequence => 0, limit => 500}),
            case Reason of completed -> ok; _ -> ?assert(lists:any(fun(E) -> maps:get(type, E) =:= <<"repair_blocked">> end, maps:get(events, Page))) end
        end, Cases)
    end) end) end, [ets, mnesia])
end}.

satisfied_without_invocation_test_() -> {timeout, 15, fun() -> with_instance(ets, fun(I, _) ->
    D = change_input(definition([{a,x}], 0, 1), <<"assess-1">>, #{<<"decision">> => <<"satisfied">>}),
    {Id, _} = submit(I, D), S = await_status(I, Id, completed),
    [Source, Repair] = maps:get(steps, S),
    ?assertMatch(#{status := satisfied, repairs_used := 0}, maps:get(repair, Repair)),
    ?assertEqual(0, maps:get(attempt_count, Repair)), ?assertEqual(maps:get(output, Source), maps:get(output, Repair)),
    receive {invoked, Id, <<"repair-1">>, _, _} -> error(unnecessary_repair) after 30 -> ok end
end) end}.

untrusted_evidence_test_() -> {timeout, 15, fun() -> with_instance(ets, fun(I, Policy) ->
    lists:foreach(fun({Input, Reason}) ->
        D = change_input(definition([{a,x}], 1, 1), <<"assess-1">>, Input),
        {Id, _} = submit(I, D), S = await_status(I, Id, failed),
        ?assertMatch(#{reason := Reason}, maps:get(repair, lists:last(maps:get(steps, S))))
    end, [{#{<<"evidence">> => <<"missing">>}, repair_evidence_required},
          {#{<<"evidence">> => <<"forged">>}, repair_forbidden}]),
    ets:insert(Policy, {repair, deny}),
    {Id, _} = submit(I, definition([{a,x}], 1, 1)),
    ?assertMatch(#{reason := repair_forbidden}, maps:get(repair, lists:last(maps:get(steps, await_status(I, Id, failed)))))
end) end}.

repair_dispatch_revocation_test_() -> {timeout, 15, fun() -> with_instance(ets, fun(I, Policy) ->
    ets:insert(Policy, {repair, {pause, self()}}),
    {Id, _} = submit(I, definition([{a,x}], 1, 1)),
    receive {authorize_repair, P1} -> P1 ! continue after 5000 -> error(no_preparation) end,
    receive {authorize_repair, P2} -> ets:insert(Policy, {repair, deny}), P2 ! continue after 5000 -> error(no_dispatch) end,
    _ = await_status(I, Id, failed),
    receive {invoked, Id, <<"repair-1">>, _, _} -> error(revoked_repair_invoked) after 30 -> ok end
end) end}.

repair_restart_test_() -> {timeout, 30, fun() -> with_store(mnesia, fun() -> with_instance(mnesia, fun(I, _) ->
    D = change_input(definition([{a,x},{a,y}], 3, 1), <<"assess-2">>, #{<<"pause">> => true}),
    {Id, _} = submit(I, D),
    receive {invoked, Id, <<"assess-2">>, _, _} -> ok after 5000 -> error(no_second_assessment) end,
    O = loom_instance:options(I), stop(I), application:stop(mnesia),
    {ok, I2} = loom_pg_test_instance:start_link((maps:with([operations, authorization], O))#{id => maps:get(instance_id, O), storage => mnesia}), unlink(I2),
    try
        %% Recovery stores suspended before the coordinator's queued bootstrap
        %% finishes synchronizing metadata. Read the command revision afterwards.
        ok = gen_server:call(loom_instance:service(I2, loom_instance_recovery), ready),
        {ok, Sup} = loom_project_sup_sup:project_pid(loom_instance:service(I2, loom_project_sup_sup), Id),
        {loom_project_coordinator, Coordinator, _, _} = lists:keyfind(loom_project_coordinator, 1, supervisor:which_children(Sup)),
        _ = loom_project_coordinator:get_status(Coordinator),
        S = await_status(I2, Id, suspended), Assessment = step(S, <<"assess-2">>),
        [Attempt] = maps:get(attempts, Assessment),
        C = #{schema_version => 1, workflow_id => Id, command_id => <<"inspect-after-restart">>,
            expected_revision => maps:get(revision, S), step_id => <<"assess-2">>, attempt_id => maps:get(attempt_id, Attempt)},
        {ok, _} = loom_control:reconcile(I2, context(), C),
        Ready = await(fun() -> R = snapshot(I2, Id), case maps:get(eligible, maps:get(continuation, R)) of true -> {ok, R}; _ -> false end end),
        RC = #{schema_version => 1, workflow_id => Id, command_id => <<"resume-after-restart">>, expected_revision => maps:get(revision, Ready)},
        {ok, Receipt} = loom_control:resume(I2, context(), RC),
        Final = await_status(I2, Id, failed),
        ?assertMatch(#{reason := repeated_candidate, repairs_used := 1}, maps:get(repair, step(Final, <<"repair-2">>))),
        ?assertEqual(1, maps:get(attempt_count, step(Final, <<"repair-1">>))),
        ?assertEqual({ok, Receipt}, loom_control:resume(I2, context(), RC)),
        ?assertEqual(maps:get(deadline_unix_ms, S), maps:get(deadline_unix_ms, Final))
    after stop(I2) end
end) end) end}.

repair_retry_admission_test_() -> {timeout, 30, fun() ->
    lists:foreach(fun(Limit) -> with_instance(ets, fun(I, _) ->
        D = change_input(definition([{a,x}], Limit, 1), <<"repair-1">>, #{<<"uncertain_first">> => true}),
        {Id, _} = submit(I, D), S = await_status(I, Id, suspended),
        [Attempt] = maps:get(attempts, step(S, <<"repair-1">>)),
        C = #{schema_version => 1, workflow_id => Id, command_id => <<"check-repair">>,
            expected_revision => maps:get(revision, S), step_id => <<"repair-1">>, attempt_id => maps:get(attempt_id, Attempt)},
        {ok, _} = loom_control:reconcile(I, context(), C),
        Ready = await(fun() -> R = snapshot(I, Id), case maps:get(eligible, maps:get(retry, maps:get(continuation, R))) of true -> {ok, R}; _ -> false end end),
        {ok, _} = loom_control:retry(I, context(), C#{command_id => <<"retry-repair">>, expected_revision => maps:get(revision, Ready)}),
        Final = await_status(I, Id, case Limit of 1 -> failed; 2 -> completed end),
        Decision = maps:get(repair, step(Final, <<"repair-1">>)),
        case Limit of
            1 -> ?assertMatch(#{reason := repair_limit_reached, repairs_used := 1}, Decision);
            2 -> ?assertMatch(#{status := admitted, repairs_used := 2, no_progress := 0}, Decision)
        end
    end) end, [1,2])
end}.

repair_budget_denial_test_() -> {timeout, 15, fun() -> with_instance(ets, #{budget_microunits => 15}, fun(I, _) ->
    {Id, _} = submit(I, definition([{a,x}], 2, 1)),
    S = await_status(I, Id, failed), Repair = step(S, <<"repair-1">>),
    ?assertMatch(#{status := admitted, repairs_used := 1}, maps:get(repair, Repair)),
    [Attempt] = maps:get(attempts, Repair),
    ?assertMatch(#{status := denied, reason := instance_budget_exhausted}, maps:get(budget, Attempt)),
    receive {invoked, Id, <<"repair-1">>, _, _} -> error(repair_over_budget) after 30 -> ok end
end) end}.

repair_revalidation_test_() -> {timeout, 20, fun() ->
    lists:foreach(fun(Reason) -> with_instance(ets, fun(I, Policy) ->
        ets:insert(Policy, {repair, {pause, self()}}),
        {Id, _} = submit(I, definition([{a,x}], 2, 1)),
        receive {authorize_repair, Scheduler} ->
            Store = loom_services:store(loom_instance:options(I)),
            {ok, P} = loom_store:get(Store, projects, Id), W = loom_workflow:metadata(P),
            case Reason of
                deadline_exceeded -> ok = loom_store:put(Store, projects, P#project{planning_context = #{workflow => W#{deadline => 1}}});
                repair_evidence_changed ->
                    [E] = loom_store:list_by(Store, executions, fun(E) -> E#execution.project_id =:= Id end),
                    Data = E#execution.result, Result = maps:get(operation_result, Data), Progress = maps:get(progress, Result),
                    ok = loom_store:put(Store, executions, E#execution{result = Data#{operation_result => Result#{progress => Progress#{candidate_digest => digest(<<"changed">>)}}}})
            end,
            ets:delete(Policy, repair), Scheduler ! continue
        after 5000 -> error(no_repair_authority) end,
        Final = await_status(I, Id, failed),
        ?assertMatch(#{reason := Reason, repairs_used := 0}, maps:get(repair, step(Final, <<"repair-1">>))),
        receive {invoked, Id, <<"repair-1">>, _, _} -> error(stale_repair_invoked) after 30 -> ok end
    end) end, [deadline_exceeded, repair_evidence_changed])
end}.

repair_contract_test() ->
    D = definition([{a,x},{b,y}], 2, 1),
    ?assertMatch({ok, _}, loom_protocol:validate(definition, D)),
    [A,R,B,T] = maps:get(steps, D),
    P = maps:get(repair, T),
    Bad = [D#{steps => [A,R,B,T#{repair => P#{max_repairs => 3}}]},
        D#{steps => [A,R,B,T#{dependencies => [<<"assess-1">>], repair => P#{evidence_step => <<"assess-1">>}}]},
        D#{steps => [A,R,B,T#{repair => P#{evidence_step => <<"missing">>}}]},
        D#{steps => [A,R#{repair => (maps:get(repair,R))#{max_no_progress => 0}},B,T]}],
    lists:foreach(fun(X) -> ?assertMatch({error, #{code := invalid_input}}, loom_protocol:validate(definition, X)) end, Bad).

definition(Pairs, Limit, Stalls) ->
    {Steps, _} = lists:foldl(fun({Pair, N}, {Acc, Previous}) ->
        A = <<"assess-", (integer_to_binary(N))/binary>>, R = <<"repair-", (integer_to_binary(N))/binary>>,
        {Candidate, Progress} = Pair,
        Assess = #{id => A, kind => operation, operation => <<"fixture.assess">>, operation_version => <<"1">>, dependencies => Previous,
            input => #{<<"name">> => A, <<"candidate">> => atom_to_binary(Candidate), <<"progress">> => atom_to_binary(Progress)}},
        Repair = #{id => R, kind => operation, operation => <<"fixture.repair">>, operation_version => <<"1">>, dependencies => [A],
            input => #{<<"name">> => R}, repair => #{group_id => <<"fixture">>, evidence_step => A, max_repairs => Limit, max_no_progress => Stalls}},
        {Acc ++ [Assess,Repair], [R]}
    end, {[], []}, lists:zip(Pairs, lists:seq(1,length(Pairs)))),
    #{schema_version => 1, name => <<"repairs">>, definition_version => <<"1">>, policy_version => <<"1">>,
        limits => #{max_steps => 32, max_attempts => 3, max_duration_ms => 60000, max_output_bytes => 4096, max_cost_microunits => 1000}, steps => Steps}.
change_input(D, Id, Values) -> D#{steps => [case maps:get(id,S) of Id -> S#{input => maps:merge(maps:get(input,S),Values)}; _ -> S end || S <- maps:get(steps,D)]}.
execute(E, #{owner := Owner}) ->
    Input = maps:get(<<"step">>, maps:get(input, E)),
    Owner ! {invoked, maps:get(workflow_id,E), maps:get(<<"name">>,Input), self(), E},
    case maps:get(<<"pause">>, Input, false) of true -> receive continue -> ok end; _ -> ok end,
    Result = result(E),
    case maps:get(<<"uncertain_first">>,Input,false) andalso maps:get(generation,E) =:= 1 of
        true -> Result#{outcome => uncertain}; false -> Result
    end.
inspect(E, _) ->
    case maps:get(operation,E) of <<"fixture.repair">> -> (result(E))#{outcome => safely_retryable}; _ -> result(E) end.
result(E) ->
    Input = maps:get(<<"step">>,maps:get(input,E)),
    R = (maps:with([schema_version,instance_id,scope,workflow_id,task_id,attempt_id,operation_id,generation,input_digest],E))#{outcome => completed, output => Input, receipt_ref => <<"verified-progress">>},
    case {maps:get(operation,E),maps:get(<<"evidence">>,Input,<<"verified">>)} of
        {_, <<"missing">>} -> maps:remove(receipt_ref,R);
        {<<"fixture.assess">>, Kind} ->
            Decision = case maps:get(<<"decision">>,Input,<<"repair">>) of <<"satisfied">> -> satisfied; _ -> repair end,
            R#{receipt_ref => case Kind of <<"forged">> -> <<"forged">>; _ -> <<"verified-progress">> end,
                progress => #{candidate_digest => digest(maps:get(<<"candidate">>,Input)), progress_digest => digest(maps:get(<<"progress">>,Input)), decision => Decision}};
        _ -> R
    end.
digest(B) -> binary:encode_hex(crypto:hash(sha256,B),lowercase).
authorize(Action, _, Resource, #{policy := Table}) ->
    case ets:lookup(Table,Action) of
        [{_,deny}] -> deny;
        [{_,{pause,Pid}}] -> Pid ! {authorize_repair,self()}, receive continue -> allow after 5000 -> deny end;
        _ when Action =:= repair ->
            case maps:get(result,maps:get(evidence,Resource)) of #{receipt_ref := <<"verified-progress">>} -> allow; _ -> deny end;
        _ -> allow
    end.
context() -> #{schema_version => 1, scope => #{application => <<"fixture">>,tenant => <<"t">>,resource => <<"r">>}, actor => #{id => <<"operator">>,authority_ref => <<"grant">>}}.
submit(I,D) ->
    C = #{schema_version => 1, command_id => integer_to_binary(erlang:unique_integer([positive,monotonic])), host_run_id => <<"repair">>, definition => D, input => #{}},
    {ok,#{workflow_id := Id}} = loom_control:submit(I,context(),C), {Id,C}.
snapshot(I,Id) -> {ok,S} = loom_query:get(I,context(),#{schema_version => 1, workflow_id => Id}), S.
step(S,Id) -> hd([T || T <- maps:get(steps,S),maps:get(id,T) =:= Id]).
await_status(I,Id,Status) -> await(fun() -> S=snapshot(I,Id), case maps:get(status,S) of Status -> {ok,S}; _ -> false end end).
await(F) -> await(F,500).
await(_,0) -> error(timeout);
await(F,N) -> case F() of {ok,V} -> V; _ -> timer:sleep(10),await(F,N-1) end.
stop(I) -> case is_process_alive(I) of true -> gen_server:stop(I,shutdown,10000); _ -> ok end.
with_instance(Storage,F) -> with_instance(Storage,#{},F).
with_instance(Storage,Overrides,F) ->
    Table=ets:new(repair_policy,[set,public]), Entry=#{module => ?MODULE, options => #{owner => self()},effect => read_only,reserve_microunits => 10},
    {ok,I}=loom_pg_test_instance:start_link(maps:merge(#{id => <<"repair-",(integer_to_binary(erlang:unique_integer([positive,monotonic])))/binary>>,storage => Storage,
        authorization => #{module => ?MODULE,options => #{policy => Table}},operations => #{{<<"fixture.assess">>,<<"1">>} => Entry,{<<"fixture.repair">>,<<"1">>} => Entry}},Overrides)),unlink(I),
    try F(I,Table) after stop(I),ets:delete(Table) end.
with_store(ets,F) -> F();
with_store(mnesia,F) ->
    Old=application:get_env(mnesia,dir), WasRunning=lists:keymember(mnesia,1,application:which_applications()),
    application:stop(mnesia),Dir=filename:join("/tmp","loom-repair-"++integer_to_list(erlang:system_time(nanosecond))),
    application:set_env(mnesia,dir,Dir),
    try F() after application:stop(mnesia),
        case Old of {ok,V} -> application:set_env(mnesia,dir,V); _ -> application:unset_env(mnesia,dir) end,
        case WasRunning of true -> application:ensure_all_started(mnesia); _ -> ok end,file:del_dir_r(Dir) end.
