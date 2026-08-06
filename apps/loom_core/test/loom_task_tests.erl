-module(loom_task_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").

setup() ->
    application:set_env(loom_store, backend, loom_store_ets),
    ok = loom_store:init().

status(Pid) -> (loom_task:get_task(Pid))#task.status.

happy_path_test() ->
    setup(),
    Task = #task{id = <<"t1">>, project_id = <<"p1">>},
    {ok, Pid} = loom_task:start_link(Task, undefined),
    ?assertEqual(waiting_dependencies, status(Pid)),
    ok = loom_task:mark_ready(Pid),
    ?assertEqual(ready, status(Pid)),
    ok = loom_task:start_running(Pid),
    ?assertEqual(running, status(Pid)),
    ok = loom_task:complete_running(Pid, #{exit_status => 0}),
    ?assertEqual(validating, status(Pid)),
    ok = loom_task:validation_result(Pid, succeeded),
    ?assertEqual(reviewing, status(Pid)),
    ok = loom_task:review_result(Pid, accept),
    ?assertEqual(completed, status(Pid)).

validation_retry_then_escalate_test() ->
    setup(),
    Task = #task{id = <<"t2">>, project_id = <<"p1">>, retry_policy = #{max_attempts => 2, attempts => 0}},
    {ok, Pid} = loom_task:start_link(Task, undefined),
    ok = loom_task:mark_ready(Pid),
    ok = loom_task:start_running(Pid),
    ok = loom_task:complete_running(Pid, #{}),
    ok = loom_task:validation_result(Pid, failed),
    ?assertEqual(ready, status(Pid)),
    ok = loom_task:start_running(Pid),
    ok = loom_task:complete_running(Pid, #{}),
    ok = loom_task:validation_result(Pid, failed),
    ?assertEqual(escalated_for_human_review, status(Pid)),
    ok = loom_task:resolve_escalation(Pid, retry),
    ?assertEqual(ready, status(Pid)),
    ?assertEqual(0, maps:get(attempts, (loom_task:get_task(Pid))#task.retry_policy)).

escalation_abandon_test() ->
    setup(),
    Task = #task{id = <<"t2b">>, project_id = <<"p1">>, retry_policy = #{max_attempts => 1, attempts => 0}},
    {ok, Pid} = loom_task:start_link(Task, undefined),
    ok = loom_task:mark_ready(Pid),
    ok = loom_task:start_running(Pid),
    ok = loom_task:complete_running(Pid, #{}),
    ok = loom_task:validation_result(Pid, failed),
    ?assertEqual(escalated_for_human_review, status(Pid)),
    ok = loom_task:resolve_escalation(Pid, abandon),
    ?assertEqual(failed, status(Pid)).

review_revision_required_test() ->
    setup(),
    Task = #task{id = <<"t3">>, project_id = <<"p1">>},
    {ok, Pid} = loom_task:start_link(Task, undefined),
    ok = loom_task:mark_ready(Pid),
    ok = loom_task:start_running(Pid),
    ok = loom_task:complete_running(Pid, #{}),
    ok = loom_task:validation_result(Pid, succeeded),
    ok = loom_task:review_result(Pid, revision_required),
    ?assertEqual(ready, status(Pid)).

review_retry_escalates_test() ->
    setup(),
    Task = #task{id = <<"t3b">>, project_id = <<"p1">>, retry_policy = #{max_attempts => 1, attempts => 0}},
    {ok, Pid} = loom_task:start_link(Task, undefined),
    ok = loom_task:mark_ready(Pid),
    ok = loom_task:start_running(Pid),
    ok = loom_task:complete_running(Pid, #{}),
    ok = loom_task:validation_result(Pid, succeeded),
    ok = loom_task:review_result(Pid, revision_required, #{feedback => <<"needs work">>}),
    ?assertEqual(escalated_for_human_review, status(Pid)),
    [History] = (loom_task:get_task(Pid))#task.review_history,
    ?assertEqual(revision_required, maps:get(verdict, History)).

cancel_test() ->
    setup(),
    Task = #task{id = <<"t4">>, project_id = <<"p1">>},
    {ok, Pid} = loom_task:start_link(Task, undefined),
    ok = loom_task:mark_ready(Pid),
    ok = loom_task:cancel(Pid),
    ?assertEqual(cancelled, status(Pid)).

reject_test() ->
    setup(),
    Task = #task{id = <<"t5">>, project_id = <<"p1">>},
    {ok, Pid} = loom_task:start_link(Task, undefined),
    ok = loom_task:mark_ready(Pid),
    ok = loom_task:start_running(Pid),
    ok = loom_task:complete_running(Pid, #{}),
    ok = loom_task:validation_result(Pid, succeeded),
    ok = loom_task:review_result(Pid, reject),
    ?assertEqual(failed, status(Pid)).

events_persisted_test() ->
    setup(),
    Task = #task{id = <<"t6">>, project_id = <<"p-events">>},
    {ok, Pid} = loom_task:start_link(Task, undefined),
    ok = loom_task:mark_ready(Pid),
    Types = [E#event.type || E <- loom_store:list_events(<<"p-events">>)],
    ?assert(lists:member(task_created, Types)),
    ?assert(lists:member(task_ready, Types)).

task_persisted_in_store_test() ->
    setup(),
    Task = #task{id = <<"t7">>, project_id = <<"p1">>},
    {ok, Pid} = loom_task:start_link(Task, undefined),
    ok = loom_task:mark_ready(Pid),
    {ok, Stored} = loom_store:get(tasks, <<"t7">>),
    ?assertEqual(ready, Stored#task.status).
