-module(loom_task_tests).

-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").

setup() ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init().

status(Pid) -> (loom_code_task:get_task(Pid))#task.status.

happy_path_test() ->
    setup(),
    Task = #task{id = <<"t1">>, project_id = <<"p1">>},
    {ok, Pid} = loom_code_task:start_link(Task, undefined),
    ?assertEqual(waiting_dependencies, status(Pid)),
    ok = loom_code_task:mark_ready(Pid),
    ?assertEqual(ready, status(Pid)),
    ok = loom_code_task:start_running(Pid),
    ?assertEqual(running, status(Pid)),
    ok = loom_code_task:complete_running(Pid, #{exit_status => 0}),
    ?assertEqual(validating, status(Pid)),
    ok = loom_code_task:validation_result(Pid, succeeded),
    ?assertEqual(reviewing, status(Pid)),
    ok = loom_code_task:review_result(Pid, accept),
    ?assertEqual(completed, status(Pid)).

validation_retry_then_escalate_test() ->
    setup(),
    Task = #task{id = <<"t2">>, project_id = <<"p1">>, retry_policy = #{max_attempts => 2, attempts => 0}},
    {ok, Pid} = loom_code_task:start_link(Task, undefined),
    ok = loom_code_task:mark_ready(Pid),
    ok = loom_code_task:start_running(Pid),
    ok = loom_code_task:complete_running(Pid, #{}),
    ok = loom_code_task:validation_result(Pid, failed),
    ?assertEqual(ready, status(Pid)),
    ok = loom_code_task:start_running(Pid),
    ok = loom_code_task:complete_running(Pid, #{}),
    ok = loom_code_task:validation_result(Pid, failed),
    ?assertEqual(escalated_for_human_review, status(Pid)),
    ok = loom_code_task:resolve_escalation(Pid, retry),
    ?assertEqual(ready, status(Pid)),
    ?assertEqual(0, maps:get(attempts, (loom_code_task:get_task(Pid))#task.retry_policy)).

escalation_abandon_test() ->
    setup(),
    Task = #task{id = <<"t2b">>, project_id = <<"p1">>, retry_policy = #{max_attempts => 1, attempts => 0}},
    {ok, Pid} = loom_code_task:start_link(Task, undefined),
    ok = loom_code_task:mark_ready(Pid),
    ok = loom_code_task:start_running(Pid),
    ok = loom_code_task:complete_running(Pid, #{}),
    ok = loom_code_task:validation_result(Pid, failed),
    ?assertEqual(escalated_for_human_review, status(Pid)),
    ok = loom_code_task:resolve_escalation(Pid, abandon),
    ?assertEqual(failed, status(Pid)).

review_revision_required_test() ->
    setup(),
    Task = #task{id = <<"t3">>, project_id = <<"p1">>},
    {ok, Pid} = loom_code_task:start_link(Task, undefined),
    ok = loom_code_task:mark_ready(Pid),
    ok = loom_code_task:start_running(Pid),
    ok = loom_code_task:complete_running(Pid, #{}),
    ok = loom_code_task:validation_result(Pid, succeeded),
    ok = loom_code_task:review_result(Pid, revision_required),
    ?assertEqual(ready, status(Pid)).

review_retry_escalates_test() ->
    setup(),
    Task = #task{id = <<"t3b">>, project_id = <<"p1">>, retry_policy = #{max_attempts => 1, attempts => 0}},
    {ok, Pid} = loom_code_task:start_link(Task, undefined),
    ok = loom_code_task:mark_ready(Pid),
    ok = loom_code_task:start_running(Pid),
    ok = loom_code_task:complete_running(Pid, #{}),
    ok = loom_code_task:validation_result(Pid, succeeded),
    ok = loom_code_task:review_result(Pid, revision_required, #{feedback => <<"needs work">>}),
    ?assertEqual(escalated_for_human_review, status(Pid)),
    [History] = (loom_code_task:get_task(Pid))#task.review_history,
    ?assertEqual(revision_required, maps:get(verdict, History)).

cancel_test() ->
    setup(),
    Task = #task{id = <<"t4">>, project_id = <<"p1">>},
    {ok, Pid} = loom_code_task:start_link(Task, undefined),
    ok = loom_code_task:mark_ready(Pid),
    ok = loom_code_task:cancel(Pid),
    ?assertEqual(cancelled, status(Pid)).

reject_test() ->
    setup(),
    Task = #task{id = <<"t5">>, project_id = <<"p1">>},
    {ok, Pid} = loom_code_task:start_link(Task, undefined),
    ok = loom_code_task:mark_ready(Pid),
    ok = loom_code_task:start_running(Pid),
    ok = loom_code_task:complete_running(Pid, #{}),
    ok = loom_code_task:validation_result(Pid, succeeded),
    ok = loom_code_task:review_result(Pid, reject),
    ?assertEqual(failed, status(Pid)).

events_persisted_test() ->
    setup(),
    Task = #task{id = <<"t6">>, project_id = <<"p-events">>},
    {ok, Pid} = loom_code_task:start_link(Task, undefined),
    ok = loom_code_task:mark_ready(Pid),
    sync(Pid),
    Types = [E#event.type || E <- loom_code_store:list_events(<<"p-events">>)],
    ?assert(lists:member(task_created, Types)),
    ?assert(lists:member(task_ready, Types)).

task_persisted_in_store_test() ->
    setup(),
    Task = #task{id = <<"t7">>, project_id = <<"p1">>},
    {ok, Pid} = loom_code_task:start_link(Task, undefined),
    ok = loom_code_task:mark_ready(Pid),
    sync(Pid),
    {ok, Stored} = loom_code_store:get(tasks, <<"t7">>),
    ?assertEqual(ready, Stored#task.status).

%% gen_statem sends a {call, From} clause's own {reply, From, ok} action
%% before running the new state's `enter` callback (state_enter is in
%% callback_mode/0) -- documented OTP behavior, not a Loom bug -- so
%% mark_ready/1 returning ok does not itself guarantee persist_and_log/2 has
%% run yet. A direct loom_code_store read right after a synchronous transition
%% call is racy; get_task/1 is not, since it's a second call the process
%% only dequeues after fully finishing the first transition (enter callback
%% included). Only tests that read the store directly instead of through
%% get_task/1 need this -- get_task/1 itself is already a safe synchronization
%% point (used everywhere else in this module via status/1).
sync(Pid) -> _ = loom_code_task:get_task(Pid), ok.

%% Resuming (restart reconciliation) must land directly in the persisted
%% status instead of forcing waiting_dependencies like a fresh submission,
%% and must not silently drop prior history -- otherwise a resumed task
%% would look like it never did any of its previous work.
resumes_directly_into_persisted_status_test_() ->
    Statuses = [ready, validating, reviewing, waiting_for_repair,
                escalated_for_human_review, completed, failed, cancelled],
    [{atom_to_list(Status), ?_test(begin
        setup(),
        Parent = self(),
        Id = <<"resume-", (atom_to_binary(Status, utf8))/binary>>,
        Task = #task{id = Id, project_id = <<"p-resume">>, status = Status,
                     execution_history = [#{summary => <<"prior work">>}],
                     validation_history = [#{status => succeeded}]},
        {ok, Pid} = loom_code_task:start_link({resume, Task}, Parent),
        receive
            {task_status, NotifiedId, NotifiedStatus} ->
                ?assertEqual(Id, NotifiedId),
                ?assertEqual(Status, NotifiedStatus)
        after 1000 ->
            ?assert(false)
        end,
        Stored = loom_code_task:get_task(Pid),
        ?assertEqual(Status, Stored#task.status),
        ?assertEqual([#{summary => <<"prior work">>}], Stored#task.execution_history),
        ?assertEqual([#{status => succeeded}], Stored#task.validation_history)
    end)} || Status <- Statuses].

%% waiting_for_context's own enter handler immediately rechecks for pending
%% context and can self-transition away, independent of resume -- so this
%% only asserts the resumed entry itself is correctly notified, not the
%% state some time after (which races that recheck).
resumes_into_waiting_for_context_test() ->
    setup(),
    Parent = self(),
    Task = #task{id = <<"resume-context">>, project_id = <<"p-resume">>,
                 status = waiting_for_context},
    {ok, _Pid} = loom_code_task:start_link({resume, Task}, Parent),
    receive
        {task_status, <<"resume-context">>, waiting_for_context} -> ok
    after 1000 ->
        ?assert(false)
    end.
