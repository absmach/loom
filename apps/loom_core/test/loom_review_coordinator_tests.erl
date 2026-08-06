-module(loom_review_coordinator_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").

-export([review/2]).

accepted_review_completes_and_persists_test() ->
    with_project(<<"review-accept">>, supervised, accept, fun(ProjectSup, TaskPid) ->
        wait_until(fun() -> (loom_task:get_task(TaskPid))#task.status =:= completed end),
        Task = loom_task:get_task(TaskPid),
        [History] = Task#task.review_history,
        ?assertEqual(accept, maps:get(verdict, History)),
        [StoredReview] = loom_store:list_by(reviews, fun(Review) ->
            Review#review.task_id =:= Task#task.id
        end),
        ?assertEqual(supervised, StoredReview#review.autonomy_level),
        ?assertEqual(accept, StoredReview#review.verdict),
        stop_project(ProjectSup)
    end).

revision_required_returns_task_to_ready_test() ->
    with_project(<<"review-revision">>, trusted, revision_required, fun(ProjectSup, TaskPid) ->
        wait_until(fun() -> (loom_task:get_task(TaskPid))#task.status =:= ready end),
        Task = loom_task:get_task(TaskPid),
        ?assertEqual(1, maps:get(attempts, Task#task.retry_policy)),
        [History] = Task#task.review_history,
        ?assertEqual(revision_required, maps:get(verdict, History)),
        stop_project(ProjectSup)
    end).

rejected_review_fails_task_test() ->
    with_project(<<"review-reject">>, trusted, reject, fun(ProjectSup, TaskPid) ->
        wait_until(fun() -> (loom_task:get_task(TaskPid))#task.status =:= failed end),
        EventTypes = [Event#event.type || Event <- loom_store:list_events(<<"review-reject">>)],
        ?assert(lists:member(review_rejected, EventTypes)),
        stop_project(ProjectSup)
    end).

review(_Package, Options) ->
    Verdict = maps:get(verdict, Options),
    {ok, #{verdict => Verdict, feedback => <<"review feedback">>, findings => [<<"finding">>]}}.

with_project(ProjectId, Autonomy, Verdict, Test) ->
    application:set_env(loom_store, backend, loom_store_ets),
    ok = loom_store:init(),
    Project = #project{id = ProjectId, requested_by = <<"review-test">>, autonomy_level = Autonomy},
    TaskId = <<ProjectId/binary, "/task">>,
    Task = #task{id = TaskId, project_id = ProjectId, dependencies = [], autonomy_level = Autonomy},
    Options = #{review_enabled => true, review_adapter => ?MODULE, review_options => #{verdict => Verdict}},
    {ok, ProjectSup} = loom_project_sup:start_link(Project, [Task], Options),
    Coordinator = find_child(ProjectSup, loom_project_coordinator),
    TaskPid = wait_for_task(Coordinator, TaskId),
    wait_until(fun() -> (loom_task:get_task(TaskPid))#task.status =:= ready end),
    ok = loom_task:start_running(TaskPid),
    ok = loom_task:complete_running(TaskPid, #{exit_status => 0}),
    ok = loom_task:validation_result(TaskPid, succeeded, #{status => succeeded}),
    Test(ProjectSup, TaskPid).

wait_for_task(Coordinator, TaskId) ->
    wait_until(fun() ->
        #{task_pids := Pids} = loom_project_coordinator:get_status(Coordinator),
        maps:is_key(TaskId, Pids)
    end),
    loom_project_coordinator:get_task_pid(Coordinator, TaskId).

find_child(Sup, Id) ->
    {Id, Pid, _, _} = lists:keyfind(Id, 1, supervisor:which_children(Sup)),
    Pid.

stop_project(ProjectSup) ->
    unlink(ProjectSup),
    ok = gen_server:stop(ProjectSup, shutdown, 5000).

wait_until(Fun) -> wait_until(Fun, 100).
wait_until(_Fun, 0) -> erlang:error(wait_until_timeout);
wait_until(Fun, Attempts) ->
    case Fun() of
        true -> ok;
        false -> timer:sleep(10), wait_until(Fun, Attempts - 1)
    end.
