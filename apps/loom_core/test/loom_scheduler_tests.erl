-module(loom_scheduler_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("loom_store/include/loom_store.hrl").

-export([run/2]).

scheduler_runs_ready_task_and_releases_capacity_test() ->
    with_runtime(fun() ->
        {ProjSup, Coord, Scheduler} = start_project(<<"sched-1">>),
        TaskPid = wait_for_task(Coord, <<"task-1">>),
        wait_until(fun() -> (loom_task:get_task(TaskPid))#task.status =:= validating end),
        wait_until(fun() ->
            #{active := Active0} = loom_capacity_manager:status(),
            map_size(Active0) =:= 0
        end),
        Task = loom_task:get_task(TaskPid),
        ?assertEqual([#{summary => "worker complete"}], Task#task.execution_history),
        #{active := Active, queued := 0} = loom_capacity_manager:status(),
        ?assertEqual(0, map_size(Active)),
        #{pending := Pending, workers := Workers} = loom_scheduler:status(Scheduler),
        ?assertEqual(0, map_size(Pending)),
        ?assertEqual(0, map_size(Workers)),
        unlink(ProjSup),
        exit(ProjSup, shutdown)
    end).

scheduler_waits_for_queued_capacity_test() ->
    with_runtime(fun() ->
        {granted, Blocker} = loom_capacity_manager:request(
            <<"other">>, <<"busy">>, <<"other-user">>, normal, self()
        ),
        {ProjSup, Coord, Scheduler} = start_project(<<"sched-2">>),
        TaskPid = wait_for_task(Coord, <<"task-1">>),
        wait_until(fun() ->
            #{pending := Pending} = loom_scheduler:status(Scheduler),
            map_size(Pending) =:= 1
        end),
        ?assertEqual(ready, (loom_task:get_task(TaskPid))#task.status),
        ok = loom_capacity_manager:release(Blocker),
        wait_until(fun() -> (loom_task:get_task(TaskPid))#task.status =:= validating end),
        unlink(ProjSup),
        exit(ProjSup, shutdown)
    end).

scheduler_runs_validation_after_worker_test() ->
    with_runtime(fun() ->
        ProjectId = <<"sched-validation">>,
        Project = #project{id = ProjectId, requested_by = <<"scheduler-test">>},
        Task = #task{id = <<"task-validation">>, project_id = ProjectId, dependencies = []},
        Options = #{
            scheduler_enabled => true,
            worker_adapter => ?MODULE,
            validation_enabled => true,
            validation_commands => [#{name => test, command => "sh", args => ["-c", "exit 0"]}]
        },
        {ok, ProjSup} = loom_project_sup:start_link(Project, [Task], Options),
        Coord = find_child(ProjSup, loom_project_coordinator),
        TaskPid = wait_for_task(Coord, <<"task-validation">>),
        wait_until(fun() -> (loom_task:get_task(TaskPid))#task.status =:= reviewing end),
        [Validation] = (loom_task:get_task(TaskPid))#task.validation_history,
        ?assertEqual(succeeded, maps:get(status, Validation)),
        unlink(ProjSup),
        exit(ProjSup, shutdown)
    end).

run(_TaskPackage, _Options) ->
    {ok, #{summary => "worker complete"}}.

start_project(ProjectId) ->
    Project = #project{id = ProjectId, requested_by = <<"scheduler-test">>},
    Task = #task{id = <<"task-1">>, project_id = ProjectId, dependencies = []},
    Options = #{
        scheduler_enabled => true,
        worker_adapter => ?MODULE,
        worker_options => #{}
    },
    {ok, ProjSup} = loom_project_sup:start_link(Project, [Task], Options),
    Coord = find_child(ProjSup, loom_project_coordinator),
    Scheduler = find_child(ProjSup, loom_scheduler),
    {ProjSup, Coord, Scheduler}.

wait_for_task(Coord, TaskId) ->
    wait_until(fun() ->
        #{task_pids := Pids} = loom_project_coordinator:get_status(Coord),
        maps:is_key(TaskId, Pids)
    end),
    loom_project_coordinator:get_task_pid(Coord, TaskId).

find_child(Sup, Id) ->
    wait_until(fun() ->
        lists:keymember(Id, 1, supervisor:which_children(Sup))
    end),
    {Id, Pid, _, _} = lists:keyfind(Id, 1, supervisor:which_children(Sup)),
    Pid.

with_runtime(Test) ->
    application:set_env(loom_store, backend, loom_store_ets),
    ok = loom_store:init(),
    stop_registered(loom_capacity_manager),
    {ok, CapacityPid} = loom_capacity_manager:start_link(#{max_workers => 1}),
    unlink(CapacityPid),
    ensure_worker_sup(),
    try Test()
    after
        gen_server:stop(CapacityPid)
    end.

ensure_worker_sup() ->
    case whereis(loom_worker_sup) of
        undefined ->
            {ok, Pid} = loom_worker_sup:start_link(),
            unlink(Pid),
            ok;
        _ -> ok
    end.

stop_registered(Name) ->
    case whereis(Name) of
        undefined -> ok;
        Pid ->
            unlink(Pid),
            gen_server:stop(Pid)
    end.

wait_until(Fun) -> wait_until(Fun, 100).
wait_until(_Fun, 0) -> erlang:error(wait_until_timeout);
wait_until(Fun, Attempts) ->
    case Fun() of
        true -> ok;
        false ->
            timer:sleep(10),
            wait_until(Fun, Attempts - 1)
    end.
