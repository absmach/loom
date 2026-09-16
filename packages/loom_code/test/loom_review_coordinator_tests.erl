-module(loom_review_coordinator_tests).

-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").

-export([review/2]).

accepted_review_completes_and_persists_test() ->
    with_project(<<"review-accept">>, supervised, accept, fun(ProjectSup, TaskPid) ->
        wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= completed end),
        Task = loom_code_task:get_task(TaskPid),
        [History] = Task#task.review_history,
        ?assertEqual(accept, maps:get(verdict, History)),
        [StoredReview] = loom_code_store:list_by(reviews, fun(Review) ->
            Review#review.task_id =:= Task#task.id
        end),
        ?assertEqual(supervised, StoredReview#review.autonomy_level),
        ?assertEqual(accept, StoredReview#review.verdict),
        stop_project(ProjectSup)
    end).

revision_required_returns_task_to_ready_test() ->
    with_project(<<"review-revision">>, trusted, revision_required, fun(ProjectSup, TaskPid) ->
        wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= ready end),
        Task = loom_code_task:get_task(TaskPid),
        ?assertEqual(1, maps:get(attempts, Task#task.retry_policy)),
        [History] = Task#task.review_history,
        ?assertEqual(revision_required, maps:get(verdict, History)),
        stop_project(ProjectSup)
    end).

rejected_review_fails_task_test() ->
    with_project(<<"review-reject">>, trusted, reject, fun(ProjectSup, TaskPid) ->
        wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= failed end),
        EventTypes = [Event#event.type || Event <- loom_code_store:list_events(<<"review-reject">>)],
        ?assert(lists:member(review_rejected, EventTypes)),
        stop_project(ProjectSup)
    end).

review_job_dies_with_review_coordinator_on_crash_test() ->
    Parent = self(),
    with_project(<<"review-crash">>, supervised, undefined, #{block => Parent},
        fun(ProjectSup, _TaskPid) ->
            ReviewCoord = find_child(ProjectSup, loom_review_coordinator),
            ReviewerPid = receive
                {review_blocked, Pid} -> Pid
            after 2000 -> error(review_not_started)
            end,
            ReviewerRef = monitor(process, ReviewerPid),
            %% A one_for_all restart of the project (triggered here by ending
            %% the review coordinator, the same as any coordinator crash
            %% would) must take the in-flight review job down with it. `shutdown`
            %% still kills this non-trapping gen_server immediately, without the
            %% verbose SASL crash report an untrappable `kill` would generate.
            exit(ReviewCoord, shutdown),
            receive
                {'DOWN', ReviewerRef, process, ReviewerPid, _Reason} -> ok
            after 2000 ->
                ?assert(false)
            end,
            %% Don't wait for a synchronous, full graceful stop here: the
            %% project just underwent a live one_for_all restart, and an
            %% unrelated, pre-existing shutdown-handling gap in the
            %% acceptance/repair/question coordinators (trapping exits without
            %% reacting to an ordinary shutdown signal) can otherwise leave
            %% this teardown waiting out their 5s supervisor kill escalation.
            unlink(ProjectSup),
            exit(ProjectSup, shutdown)
        end).

review(_Package, #{block := Parent}) ->
    Parent ! {review_blocked, self()},
    receive never -> ok end;
review(_Package, Options) ->
    Verdict = maps:get(verdict, Options),
    {ok, #{verdict => Verdict, feedback => <<"review feedback">>, findings => [<<"finding">>]}}.

with_project(ProjectId, Autonomy, Verdict, Test) ->
    with_project(ProjectId, Autonomy, Verdict, #{}, Test).

with_project(ProjectId, Autonomy, Verdict, ExtraReviewOptions, Test) ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    Project = #project{id = ProjectId, requested_by = <<"review-test">>, autonomy_level = Autonomy},
    TaskId = <<ProjectId/binary, "/task">>,
    Task = #task{id = TaskId, project_id = ProjectId, dependencies = [], autonomy_level = Autonomy},
    ReviewOptions = maps:merge(#{verdict => Verdict}, ExtraReviewOptions),
    Options = #{review_enabled => true, review_adapter => ?MODULE, review_options => ReviewOptions},
    {ok, ProjectSup} = loom_code_project_sup:start_link(Project, [Task], Options),
    Coordinator = find_child(ProjectSup, loom_code_project_coordinator),
    TaskPid = wait_for_task(Coordinator, TaskId),
    wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= ready end),
    ok = loom_code_task:start_running(TaskPid),
    ok = loom_code_task:complete_running(TaskPid, #{exit_status => 0}),
    ok = loom_code_task:validation_result(TaskPid, succeeded, #{status => succeeded}),
    Test(ProjectSup, TaskPid).

wait_for_task(Coordinator, TaskId) ->
    wait_until(fun() ->
        #{task_pids := Pids} = loom_code_project_coordinator:get_status(Coordinator),
        maps:is_key(TaskId, Pids)
    end),
    loom_code_project_coordinator:get_task_pid(Coordinator, TaskId).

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
