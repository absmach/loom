-module(loom_question_coordinator_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").
-export([clarify/2]).

answer_resumes_waiting_task_test() ->
    with_project(#{adapter => ?MODULE, adapter_options => #{result => answer()}}, fun(TaskPid, Id) ->
        wait(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= ready end),
        {ok, I} = loom_code_store:get(context_items, Id),
        ?assertEqual(resolved, I#context_item.status),
        ?assertEqual(<<"planner">>, I#context_item.resolved_by),
        ?assertEqual(1, maps:get(attempts, (loom_code_task:get_task(TaskPid))#task.retry_policy)),
        ?assertEqual(1, length((loom_code_task:get_task(TaskPid))#task.execution_history))
    end).

operator_deferral_keeps_task_waiting_test() ->
    Result = {ok, #{<<"decision">> => <<"operator">>, <<"answer">> => <<>>,
                   <<"reason">> => <<"The objective does not choose this product policy">>}},
    with_project(#{adapter => ?MODULE, adapter_options => #{result => Result}}, fun(TaskPid, Id) ->
        wait(fun() -> {ok, I} = loom_code_store:get(context_items, Id), I#context_item.recipient =:= operator end),
        ?assertEqual(waiting_for_context, (loom_code_task:get_task(TaskPid))#task.status),
        ?assertEqual([Id], loom_context:pending((loom_code_task:get_task(TaskPid))#task.id))
    end).

disabled_planner_defers_without_generation_test() ->
    with_project(false, fun(TaskPid, Id) ->
        wait(fun() -> {ok, I} = loom_code_store:get(context_items, Id), I#context_item.planner_status =:= escalated end),
        ?assertEqual(waiting_for_context, (loom_code_task:get_task(TaskPid))#task.status)
    end).

malformed_result_cannot_resolve_test() ->
    ?assertMatch({operator, _}, loom_clarification:normalize({ok, #{<<"decision">> => <<"approve">>}})),
    ?assertMatch({operator, _}, loom_clarification:normalize({ok, #{<<"decision">> => <<"answer">>,
        <<"answer">> => <<" ">>, <<"reason">> => <<>>}})),
    ?assertMatch({operator, _}, loom_clarification:normalize({ok, #{<<"decision">> => <<"operator">>,
        <<"answer">> => <<"invented answer">>, <<"reason">> => <<"uncertain">>}})).

clarify(#{repository_context := #{baseline_revision := Baseline}, question := Question}, Options) ->
    ?assertEqual(<<"planner">>, maps:get(<<"recipient">>, Question)),
    ?assertEqual(Baseline, maps:get(baseline_revision, maps:get(repository_snapshot, Options))),
    maps:get(result, Options).

answer() -> {ok, #{<<"decision">> => <<"answer">>, <<"answer">> => <<"Use the committed README contract">>, <<"reason">> => <<>>}}.

with_project(Config, Fun) ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    {ok, Context} = loom_context:start_link(),
    try loom_repository_context_tests:with_repo(fun(Repo) ->
        Id = integer_to_binary(erlang:unique_integer([positive])),
        TaskId = <<Id/binary, "/task">>,
        {ok, Snapshot} = loom_repository_context:open(#{repo_path => Repo}),
        Project = #project{id = Id, objective_document = #objective_document{objective = <<"Implement the existing contract">>}},
        Task = #task{id = TaskId, project_id = Id, title = <<"Parser">>, description = <<"Use existing interfaces">>,
                     base_commit = maps:get(baseline_revision, Snapshot)},
        {ok, Sup} = loom_code_project_sup:start_link(Project, [Task], #{question_planner => Config, repo_path => Repo}),
        unlink(Sup),
        try
            {loom_code_project_coordinator, Coordinator, _, _} = lists:keyfind(loom_code_project_coordinator, 1, supervisor:which_children(Sup)),
            wait(fun() -> maps:is_key(TaskId, maps:get(task_pids, loom_code_project_coordinator:get_status(Coordinator))) end),
            TaskPid = loom_code_project_coordinator:get_task_pid(Coordinator, TaskId),
            wait(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= ready end),
            ok = loom_code_task:start_running(TaskPid),
            ok = loom_code_store:put(executions, #execution{id = TaskId, task_id = TaskId, project_id = Id, status = running}),
            {ok, Token} = loom_context:issue(TaskId, self(), 10000),
            {ok, #{id := QuestionId}} = loom_context:call(Token, <<"loom_ask_question">>, #{
                <<"question">> => <<"Which existing interface applies?">>, <<"recipient">> => <<"planner">>,
                <<"blocking">> => true, <<"idempotency_key">> => <<"interface">>}),
            ok = loom_code_task:complete_running(TaskPid, #{summary => <<"Waiting for clarification">>}),
            Fun(TaskPid, QuestionId)
        after
            Ref = monitor(process, Sup), exit(Sup, shutdown),
            receive {'DOWN', Ref, process, Sup, _} -> ok after 1000 -> error(shutdown_timeout) end
        end
    end) after gen_server:stop(Context), ets:delete_all_objects(context_items) end.

wait(Fun) -> wait(Fun, 200).
wait(_, 0) -> error(wait_timeout);
wait(Fun, N) -> case Fun() of true -> ok; false -> timer:sleep(5), wait(Fun, N - 1) end.
