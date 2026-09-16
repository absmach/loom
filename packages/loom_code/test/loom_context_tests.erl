-module(loom_context_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").

scope_and_shared_context_test() -> with_context(fun() ->
    A = execution(<<"ctx-a">>, <<"ctx-project">>),
    B = execution(<<"ctx-b">>, <<"ctx-project">>),
    Other = execution(<<"ctx-other">>, <<"ctx-private">>),
    {ok, TokenA} = loom_context:issue(A#execution.id, self(), 10000),
    {ok, TokenB} = loom_context:issue(B#execution.id, self(), 10000),
    {ok, TokenOther} = loom_context:issue(Other#execution.id, self(), 10000),
    Args = finding(),
    {ok, First = #{id := Id}} = loom_context:call(TokenA, <<"loom_publish_finding">>, Args),
    ?assertEqual({ok, First}, loom_context:call(TokenA, <<"loom_publish_finding">>, Args)),
    ?assertEqual({error, idempotency_conflict}, loom_context:call(TokenA, <<"loom_publish_finding">>, Args#{<<"summary">> => <<"different">>})),
    {ok, #{items := [#{id := Id}]}} = loom_context:call(TokenB, <<"loom_read_context">>, #{}),
    {ok, #{items := []}} = loom_context:call(TokenOther, <<"loom_read_context">>, #{}),
    ?assertEqual({error, invalid_arguments}, loom_context:call(TokenOther, <<"loom_read_context">>, #{<<"project_id">> => <<"ctx-project">>})),
    ?assertEqual({error, unknown_tool}, loom_context:call(TokenA, <<"approve">>, #{})),
    ?assertEqual({error, unauthorized}, loom_context:call(<<"wrong">>, <<"tools/list">>, #{})),
    ok = loom_context:revoke(TokenA),
    ?assertEqual({error, unauthorized}, loom_context:call(TokenA, <<"tools/list">>, #{}))
end).

scope_lifecycle_test() -> with_context(fun() ->
    E = execution(<<"ctx-life">>, <<"ctx-life-project">>),
    Owner = spawn(fun() -> receive stop -> ok end end),
    {ok, Token} = loom_context:issue(E#execution.id, Owner, 10000),
    Owner ! stop,
    wait(fun() -> loom_context:call(Token, <<"tools/list">>, #{}) =:= {error, unauthorized} end),
    {ok, Expiring} = loom_context:issue(E#execution.id, self(), 1),
    timer:sleep(3),
    ?assertEqual({error, expired_scope}, loom_context:call(Expiring, <<"tools/list">>, #{})),
    {ok, Cancelled} = loom_context:issue(E#execution.id, self(), 10000),
    ok = loom_code_store:put(executions, E#execution{status = cancelled}),
    ?assertEqual({error, stale_execution}, loom_context:call(Cancelled, <<"tools/list">>, #{})),
    ok = loom_code_store:put(executions, E),
    gen_server:stop(loom_context), {ok, _} = loom_context:start_link(),
    ?assertEqual({error, unauthorized}, loom_context:call(Cancelled, <<"tools/list">>, #{}))
end).

finding_applicability_is_consumer_specific_test() -> with_context(fun() ->
    loom_repository_context_tests:with_repo(fun(Repo) ->
        {ok, Snapshot} = loom_repository_context:open(#{repo_path => Repo}),
        Baseline = maps:get(baseline_revision, Snapshot),
        E0 = execution(<<"applicability">>, <<"applicability-project">>),
        E = E0#execution{base_commit = Baseline, worktree = Repo},
        ok = loom_code_store:put(executions, E),
        {ok, Token} = loom_context:issue(E#execution.id, self(), 10000),
        {ok, #{id := Id} = Published} = loom_context:call(Token, <<"loom_publish_finding">>,
            (finding())#{<<"source_revision">> => Baseline}),
        ?assertNot(maps:is_key(applicability, Published)),
        {ok, #{baseline_revision := Baseline, items := [#{id := Id, applicability := Verified}]}} =
            loom_context:call(Token, <<"loom_read_context">>, #{}),
        ?assertMatch(#{status := verified, reason := same_revision}, Verified),
        ok = file:write_file(filename:join(Repo, "README.md"), <<"Different contract\n">>),
        loom_repository_context_tests:git(Repo, ["add", "."]),
        loom_repository_context_tests:git(Repo, ["commit", "-m", "Different consumer baseline"]),
        {ok, Next} = loom_repository_context:open(#{repo_path => Repo}),
        ?assertMatch(#{items := [#{id := Id, applicability := #{status := stale,
            reason := repository_changed}}], truncated := false},
            loom_context:shared(E#execution.project_id, Next, 20)),
        %% Worker applicability stays pinned to the captured execution baseline.
        ?assertMatch({ok, #{items := [#{applicability := #{status := verified}}]}},
            loom_context:call(Token, <<"loom_read_context">>, #{})),
        Reads = [Event || Event = #event{type = context_read, project_id = P} <- loom_code_store:list(events),
                          P =:= E#execution.project_id],
        ?assert(lists:any(fun(#event{payload = Payload}) ->
            maps:get(finding_applicability, Payload, []) =:= [#{id => Id, applicability => Verified}]
        end, Reads)),
        ?assertEqual(#{items => [], truncated => false}, loom_context:shared(<<"other-project">>, Next, 20))
    end)
end).

blocking_request_and_resolution_test() -> with_context(fun() ->
    E = execution(<<"ctx-block">>, <<"ctx-block-project">>),
    {ok, Stored} = loom_code_store:get(tasks, E#execution.task_id),
    {ok, TaskPid} = loom_code_task:start_link(Stored, undefined),
    try
        ok = loom_code_task:mark_ready(TaskPid), ok = loom_code_task:start_running(TaskPid),
        {ok, Token} = loom_context:issue(E#execution.id, self(), 10000),
        {ok, #{id := Id, event_id := Before}} = loom_context:call(Token, <<"loom_ask_question">>, question()),
        ?assertEqual([Id], loom_context:pending(E#execution.task_id)),
        ok = loom_code_task:complete_running(TaskPid, #{summary => <<"waiting for answer">>}),
        ?assertEqual(waiting_for_context, (loom_code_task:get_task(TaskPid))#task.status),
        ?assertEqual({error, stale_execution}, loom_context:call(Token, <<"loom_read_context">>, #{})),
        {ok, #{status := resolved}} = loom_context:resolve(Id, <<"Reject unknown fields">>, <<"operator">>),
        ?assertEqual([], loom_context:pending(E#execution.task_id)),
        loom_code_task:context_resolved(TaskPid),
        wait(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= ready end),
        ?assertEqual(1, maps:get(attempts, (loom_code_task:get_task(TaskPid))#task.retry_policy)),
        ok = loom_code_task:start_running(TaskPid),
        {ok, #{items := [#{id := Id, answer := <<"Reject unknown fields">>}]}} =
            loom_context:call(Token, <<"loom_read_context">>, #{<<"after_id">> => Before}),
        ok = loom_code_task:complete_running(TaskPid, #{summary => <<"answer applied">>}),
        ?assertEqual(validating, (loom_code_task:get_task(TaskPid))#task.status)
    after gen_statem:stop(TaskPid) end
end).

input_bounds_and_pagination_test() -> with_context(fun() ->
    E = execution(<<"ctx-bounds">>, <<"ctx-bounds-project">>),
    {ok, Token} = loom_context:issue(E#execution.id, self(), 10000),
    Invalid = [finding_without_key, #{<<"idempotency_key">> => <<"x">>},
        (finding())#{<<"summary">> => binary:copy(<<"x">>, 513)},
        (finding())#{<<"source_revision">> => <<"main">>},
        (finding())#{<<"task_id">> => <<"someone-else">>}],
    lists:foreach(fun(A) -> ?assertEqual({error, invalid_arguments},
        loom_context:call(Token, <<"loom_publish_finding">>, A)) end, Invalid),
    {ok, #{id := A}} = loom_context:call(Token, <<"loom_publish_finding">>, finding()),
    {ok, #{id := B}} = loom_context:call(Token, <<"loom_ask_question">>, question()),
    {ok, #{items := [#{id := A}], next_cursor := Cursor, truncated := true}} =
        loom_context:call(Token, <<"loom_read_context">>, #{<<"limit">> => 1}),
    {ok, #{items := [#{id := B}], next_cursor := null}} =
        loom_context:call(Token, <<"loom_read_context">>, #{<<"after_id">> => Cursor}),
    ?assertEqual({error, invalid_arguments}, loom_context:call(Token, <<"loom_read_context">>, #{<<"limit">> => 21})),
    ?assertEqual({error, request_not_pending}, loom_context:resolve(A, <<"x">>, <<"operator">>))
end).

planner_question_ownership_and_operator_race_test() -> with_context(fun() ->
    E = execution(<<"planner-race">>, <<"planner-race-project">>),
    {ok, Token} = loom_context:issue(E#execution.id, self(), 10000),
    {ok, #{id := OperatorId}} = loom_context:call(Token, <<"loom_ask_question">>, question()),
    {ok, #{id := Id}} = loom_context:call(Token, <<"loom_ask_question">>,
        (question())#{<<"recipient">> => <<"planner">>, <<"idempotency_key">> => <<"technical">>}),
    ?assertEqual({error, planner_question_must_block}, loom_context:call(Token, <<"loom_ask_question">>,
        (question())#{<<"recipient">> => <<"planner">>, <<"blocking">> => false})),
    {ok, Task} = loom_code_store:get(tasks, E#execution.task_id),
    ok = loom_code_store:put(tasks, Task#task{status = waiting_for_context}),
    ?assertEqual({error, question_not_available}, loom_context:claim_question(OperatorId, E#execution.project_id, 2, 1000)),
    ?assertEqual({error, question_not_available}, loom_context:claim_question(Id, <<"other-project">>, 2, 1000)),
    {ok, #{event_id := Version}} = loom_context:claim_question(Id, E#execution.project_id, 2, 1000),
    ?assertEqual({error, question_not_available}, loom_context:claim_question(Id, E#execution.project_id, 2, 1000)),
    Parent = self(),
    spawn(fun() -> Parent ! {unauthorized_result, loom_context:finish_question(Id, Version, planner_answer())} end),
    receive {unauthorized_result, R} -> ?assertEqual({error, stale_planner_answer}, R) after 1000 -> error(timeout) end,
    {ok, _} = loom_context:resolve(Id, <<"Operator decision">>, <<"alice">>),
    ?assertEqual({error, stale_planner_answer}, loom_context:finish_question(Id, Version, planner_answer())),
    {ok, #context_item{answer = <<"Operator decision">>, resolved_by = <<"alice">>}} = loom_code_store:get(context_items, Id)
end).

planner_question_budget_and_stale_task_test() -> with_context(fun() ->
    E = execution(<<"planner-bounds">>, <<"planner-bounds-project">>),
    {ok, Token} = loom_context:issue(E#execution.id, self(), 10000),
    Ids = [begin
        {ok, #{id := Id}} = loom_context:call(Token, <<"loom_ask_question">>,
            (question())#{<<"recipient">> => <<"planner">>, <<"idempotency_key">> => Key}), Id
    end || Key <- [<<"one">>, <<"two">>]],
    [First, Second] = Ids,
    {ok, Task} = loom_code_store:get(tasks, E#execution.task_id),
    ok = loom_code_store:put(tasks, Task#task{status = waiting_for_context}),
    {ok, #{event_id := Version}} = loom_context:claim_question(First, E#execution.project_id, 1, 1000),
    ok = loom_code_store:put(tasks, Task#task{status = cancelled}),
    ?assertEqual({error, stale_planner_answer}, loom_context:finish_question(First, Version, planner_answer())),
    {ok, #context_item{status = pending, recipient = operator}} = loom_code_store:get(context_items, First),
    ok = loom_code_store:put(tasks, Task#task{status = waiting_for_context}),
    ?assertEqual({error, planner_question_limit}, loom_context:claim_question(Second, E#execution.project_id, 1, 1000)),
    {ok, #context_item{status = pending, planner_status = escalated}} = loom_code_store:get(context_items, Second)
end).

planner_owner_death_and_deadline_test() -> with_context(fun() ->
    E = execution(<<"planner-owner">>, <<"planner-owner-project">>),
    {ok, Token} = loom_context:issue(E#execution.id, self(), 10000),
    {ok, #{id := Id}} = loom_context:call(Token, <<"loom_ask_question">>, (question())#{<<"recipient">> => <<"planner">>}),
    {ok, Task} = loom_code_store:get(tasks, E#execution.task_id),
    ok = loom_code_store:put(tasks, Task#task{status = waiting_for_context}),
    Parent = self(),
    Owner = spawn(fun() ->
        {ok, _} = loom_context:claim_question(Id, E#execution.project_id, 2, 1000),
        Parent ! claimed, receive stop -> ok end
    end),
    receive claimed -> ok after 1000 -> error(timeout) end,
    Owner ! stop,
    wait(fun() -> {ok, I} = loom_code_store:get(context_items, Id), I#context_item.planner_status =:= escalated end),
    ok = loom_code_store:put(tasks, Task),
    {ok, #{id := Second}} = loom_context:call(Token, <<"loom_ask_question">>,
        (question())#{<<"recipient">> => <<"planner">>, <<"idempotency_key">> => <<"deadline">>}),
    ok = loom_code_store:put(tasks, Task#task{status = waiting_for_context}),
    {ok, #{event_id := Version}} = loom_context:claim_question(Second, E#execution.project_id, 2, 1),
    wait(fun() -> {ok, I} = loom_code_store:get(context_items, Second), I#context_item.planner_status =:= escalated end),
    ?assertEqual({error, stale_planner_answer}, loom_context:finish_question(Second, Version, planner_answer()))
end).

planner_answer() -> {ok, #{<<"decision">> => <<"answer">>, <<"answer">> => <<"Use the existing parser contract">>,
                          <<"reason">> => <<>>}}.

finding() -> #{<<"summary">> => <<"Parser rejects unknown fields">>,
    <<"source_revision">> => binary:copy(<<"a">>, 40), <<"idempotency_key">> => <<"finding-1">>}.

planning_scope_limits_and_cleanup_test() -> with_context(fun() ->
    loom_repository_context_tests:with_repo(fun(Repo) ->
        {ok, Snapshot} = loom_repository_context:open(#{repo_path => Repo}),
        {ok, Token} = loom_context:issue_planning(Snapshot, self(), #{max_calls => 2}),
        {ok, #{tools := Tools}} = loom_context:call(Token, <<"tools/list">>, #{}),
        ?assertEqual(3, length(Tools)),
        ?assertEqual({error, unknown_tool}, loom_context:call(Token, <<"loom_publish_finding">>, finding())),
        {ok, #{content := Content}} = loom_context:call(Token, <<"loom_read_file">>, #{<<"path">> => <<"README.md">>}),
        ?assertNotEqual(nomatch, binary:match(Content, <<"baseline">>)),
        ?assertEqual({error, planning_budget_exhausted}, loom_context:call(Token, <<"loom_list_files">>, #{})),
        {ok, Evidence} = loom_context:finish_planning(Token),
        ?assertEqual(2, maps:get(calls, Evidence)),
        ?assertEqual(2, length(maps:get(tool_calls, Evidence))),
        ?assertEqual(nomatch, binary:match(iolist_to_binary(json:encode(Evidence)), Token)),
        ?assertEqual({error, unauthorized}, loom_context:call(Token, <<"tools/list">>, #{})),
        {ok, Expiring} = loom_context:issue_planning(Snapshot, self(), #{timeout_ms => 1}),
        timer:sleep(3),
        ?assertEqual({error, expired_scope}, loom_context:call(Expiring, <<"tools/list">>, #{})),
        ?assertEqual({error, planning_timeout}, loom_context:finish_planning(Expiring)),
        Owner = spawn(fun() -> receive stop -> ok end end),
        {ok, Owned} = loom_context:issue_planning(Snapshot, Owner, #{}),
        ?assertEqual({error, unauthorized}, loom_context:finish_planning(Owned)),
        Owner ! stop,
        wait(fun() -> loom_context:call(Owned, <<"tools/list">>, #{}) =:= {error, unauthorized} end),
        {ok, Restarted} = loom_context:issue_planning(Snapshot, self(), #{}),
        gen_server:stop(loom_context), {ok, _} = loom_context:start_link(),
        ?assertEqual({error, unauthorized}, loom_context:call(Restarted, <<"tools/list">>, #{})),
        ?assertEqual({error, invalid_planning_limits}, loom_context:issue_planning(Snapshot, self(), #{max_calls => 0}))
    end)
end).

planning_output_budget_test() -> with_context(fun() ->
    loom_repository_context_tests:with_repo(fun(Repo) ->
        ok = file:write_file(filename:join(Repo, "long.txt"), binary:copy(<<"x">>, 2000)),
        loom_repository_context_tests:git(Repo, ["add", "."]),
        loom_repository_context_tests:git(Repo, ["commit", "-m", "Budget fixture"]),
        {ok, Snapshot} = loom_repository_context:open(#{repo_path => Repo}),
        {ok, Token} = loom_context:issue_planning(Snapshot, self(), #{max_output_bytes => 1024}),
        ?assertEqual({error, planning_budget_exhausted}, loom_context:call(Token, <<"loom_read_file">>, #{<<"path">> => <<"long.txt">>})),
        {ok, Evidence} = loom_context:finish_planning(Token),
        ?assertEqual(0, maps:get(output_bytes, Evidence))
    end)
end).
question() -> #{<<"question">> => <<"Reject unknown fields?">>, <<"blocking">> => true,
                <<"idempotency_key">> => <<"question-1">>}.
execution(Id, Project) ->
    ok = loom_code_store:put(projects, #project{id = Project, status = active}),
    ok = loom_code_store:put(tasks, #task{id = Id, project_id = Project, status = running,
        title = <<"Fixture">>, description = <<"Inspect parser">>, base_commit = binary:copy(<<"a">>, 40)}),
    E = #execution{id = Id, task_id = Id, project_id = Project, status = running},
    ok = loom_code_store:put(executions, E), E.
with_context(Fun) ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(), {ok, Pid} = loom_context:start_link(),
    try Fun() after
        try gen_server:stop(Pid) catch _:_ -> ok end,
        case whereis(loom_context) of undefined -> ok; Current -> gen_server:stop(Current) end,
        ets:delete_all_objects(context_items)
    end.
wait(Fun) -> wait(Fun, 100).
wait(_, 0) -> error(wait_timeout);
wait(Fun, N) -> case Fun() of true -> ok; false -> timer:sleep(5), wait(Fun, N-1) end.
