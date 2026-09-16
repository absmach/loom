-module(loom_scheduler_tests).

-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").

-export([run/2, run/3]).

scheduler_runs_ready_task_and_releases_capacity_test() ->
    with_runtime(fun() ->
        {ProjSup, Coord, Scheduler} = start_project(<<"sched-1">>),
        TaskPid = wait_for_task(Coord, <<"task-1">>),
        wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= validating end),
        wait_until(fun() ->
            #{active := Active0} = loom_code_capacity_manager:status(),
            map_size(Active0) =:= 0
        end),
        Task = loom_code_task:get_task(TaskPid),
        ?assertEqual([#{summary => "worker complete"}], Task#task.execution_history),
        [Execution] = loom_code_store:list_by(executions, fun(Item) ->
            Item#execution.project_id =:= <<"sched-1">> andalso Item#execution.task_id =:= <<"task-1">>
        end),
        ?assertEqual(completed, Execution#execution.status),
        ?assertEqual(?MODULE, Execution#execution.adapter),
        ?assert(is_integer(Execution#execution.started_at)),
        ?assert(is_integer(Execution#execution.finished_at)),
        #{active := Active, queued := 0} = loom_code_capacity_manager:status(),
        ?assertEqual(0, map_size(Active)),
        #{pending := Pending, workers := Workers} = loom_code_scheduler:status(Scheduler),
        ?assertEqual(0, map_size(Pending)),
        ?assertEqual(0, map_size(Workers)),
        unlink(ProjSup),
        exit(ProjSup, shutdown)
    end).

scheduler_cancels_worker_and_execution_test() ->
    with_runtime(fun() ->
        ProjectId = <<"sched-cancel">>,
        Project = #project{id = ProjectId, requested_by = <<"scheduler-test">>},
        Task = #task{id = <<"task-cancel">>, project_id = ProjectId, dependencies = []},
        Options = #{
            scheduler_enabled => true,
            worker_adapter => ?MODULE,
            worker_options => #{delay_ms => 5000}
        },
        {ok, ProjSup} = loom_code_project_sup:start_link(Project, [Task], Options),
        Coord = find_child(ProjSup, loom_code_project_coordinator),
        Scheduler = find_child(ProjSup, loom_code_scheduler),
        TaskPid = wait_for_task(Coord, <<"task-cancel">>),
        wait_until(fun() ->
            #{workers := Workers} = loom_code_scheduler:status(Scheduler),
            map_size(Workers) =:= 1
        end),
        ok = loom_code_scheduler:cancel(Scheduler, <<"task-cancel">>, <<"alice">>, <<"operator stop">>),
        wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= cancelled end),
        [Execution] = loom_code_store:list_by(executions, fun(Item) ->
            Item#execution.project_id =:= ProjectId andalso Item#execution.task_id =:= <<"task-cancel">>
        end),
        ?assertEqual(cancelled, Execution#execution.status),
        ?assertEqual(<<"alice">>, maps:get(actor, Execution#execution.cancellation)),
        #{active := Active} = loom_code_capacity_manager:status(),
        ?assertEqual(0, map_size(Active)),
        Events = loom_code_store:list_events(ProjectId),
        ?assert(lists:any(fun(Event) -> Event#event.type =:= execution_cancelled end, Events)),
        unlink(ProjSup),
        exit(ProjSup, shutdown)
    end).

scheduler_cancels_queued_task_test() ->
    with_runtime(fun() ->
        {granted, Blocker} = loom_code_capacity_manager:request(
            <<"other">>, <<"busy">>, <<"other-user">>, normal, self()
        ),
        {ProjSup, Coord, Scheduler} = start_project(<<"sched-cancel-queued">>),
        TaskPid = wait_for_task(Coord, <<"task-1">>),
        wait_until(fun() ->
            #{pending := Pending} = loom_code_scheduler:status(Scheduler),
            maps:is_key(<<"task-1">>, Pending)
        end),
        ok = loom_code_scheduler:cancel(Scheduler, <<"task-1">>, <<"alice">>, <<"no longer needed">>),
        wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= cancelled end),
        [Execution] = loom_code_store:list_by(executions, fun(Item) ->
            Item#execution.project_id =:= <<"sched-cancel-queued">> andalso Item#execution.task_id =:= <<"task-1">>
        end),
        ?assertEqual(cancelled, Execution#execution.status),
        ok = loom_code_capacity_manager:release(Blocker),
        timer:sleep(20),
        #{workers := Workers, pending := Pending} = loom_code_scheduler:status(Scheduler),
        ?assertEqual(0, map_size(Workers)),
        ?assertEqual(0, map_size(Pending)),
        unlink(ProjSup),
        exit(ProjSup, shutdown)
    end).

scheduler_releases_capacity_when_worker_crashes_test() ->
    with_runtime(fun() ->
        ProjectId = <<"sched-crash">>,
        Project = #project{id = ProjectId, requested_by = <<"scheduler-test">>},
        Task = #task{id = <<"task-crash">>, project_id = ProjectId, dependencies = []},
        Options = #{
            scheduler_enabled => true,
            worker_adapter => ?MODULE,
            worker_options => #{crash => true}
        },
        {ok, ProjSup} = loom_code_project_sup:start_link(Project, [Task], Options),
        Coord = find_child(ProjSup, loom_code_project_coordinator),
        TaskPid = wait_for_task(Coord, <<"task-crash">>),
        wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= failed end),
        [Execution] = loom_code_store:list_by(executions, fun(Item) ->
            Item#execution.project_id =:= ProjectId andalso Item#execution.task_id =:= <<"task-crash">>
        end),
        ?assertEqual(failed, Execution#execution.status),
        ?assertMatch({worker_crashed, _}, maps:get(reason, Execution#execution.result)),
        #{active := Active} = loom_code_capacity_manager:status(),
        ?assertEqual(0, map_size(Active)),
        unlink(ProjSup),
        exit(ProjSup, shutdown)
    end).

scheduler_defers_capacity_release_until_cleanup_confirmed_test() ->
    with_runtime(fun() ->
        Table = ets:new(fake_alive, [set, public]),
        GuardPid = fake_guard_1,
        ets:insert(Table, {GuardPid, true}),
        ProjectId = <<"sched-forced-death">>,
        Project = #project{id = ProjectId, requested_by = <<"scheduler-test">>},
        Task = #task{id = <<"task-forced-death">>, project_id = ProjectId, dependencies = []},
        Options = #{
            scheduler_enabled => true,
            worker_adapter => ?MODULE,
            worker_options => #{forced_death => GuardPid},
            capacity_reconcile_poll_ms => 10,
            process_alive_check => fun(Pid) -> alive(Table, Pid) end
        },
        {ok, ProjSup} = loom_code_project_sup:start_link(Project, [Task], Options),
        Coord = find_child(ProjSup, loom_code_project_coordinator),
        TaskPid = wait_for_task(Coord, <<"task-forced-death">>),
        wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= failed end),
        %% Task bookkeeping finishes immediately; capacity must stay held while
        %% the (simulated) OS cleanup is still reported as running.
        #{active := Active0} = loom_code_capacity_manager:status(),
        ?assertEqual(1, map_size(Active0)),
        ets:insert(Table, {GuardPid, false}),
        wait_until(fun() ->
            #{active := Active} = loom_code_capacity_manager:status(),
            map_size(Active) =:= 0
        end),
        unlink(ProjSup),
        exit(ProjSup, shutdown)
    end).

scheduler_capacity_release_times_out_and_logs_event_test() ->
    with_runtime(fun() ->
        Table = ets:new(fake_alive, [set, public]),
        GuardPid = fake_guard_2,
        ets:insert(Table, {GuardPid, true}),
        ProjectId = <<"sched-forced-death-timeout">>,
        Project = #project{id = ProjectId, requested_by = <<"scheduler-test">>},
        Task = #task{id = <<"task-forced-death-timeout">>, project_id = ProjectId, dependencies = []},
        Options = #{
            scheduler_enabled => true,
            worker_adapter => ?MODULE,
            worker_options => #{forced_death => GuardPid},
            capacity_reconcile_poll_ms => 10,
            capacity_reconcile_timeout_ms => 30,
            process_alive_check => fun(Pid) -> alive(Table, Pid) end
        },
        {ok, ProjSup} = loom_code_project_sup:start_link(Project, [Task], Options),
        Coord = find_child(ProjSup, loom_code_project_coordinator),
        TaskPid = wait_for_task(Coord, <<"task-forced-death-timeout">>),
        wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= failed end),
        %% The fake OS process never goes away; the bounded timeout must still
        %% release the slot instead of holding it forever.
        wait_until(fun() ->
            #{active := Active} = loom_code_capacity_manager:status(),
            map_size(Active) =:= 0
        end),
        Events = loom_code_store:list_events(ProjectId),
        ?assert(lists:any(fun(Event) -> Event#event.type =:= capacity_reconcile_timeout end, Events)),
        unlink(ProjSup),
        exit(ProjSup, shutdown)
    end).

alive(Table, Pid) ->
    case ets:lookup(Table, Pid) of
        [{_, V}] -> V;
        [] -> false
    end.

scheduler_waits_for_queued_capacity_test() ->
    with_runtime(fun() ->
        {granted, Blocker} = loom_code_capacity_manager:request(
            <<"other">>, <<"busy">>, <<"other-user">>, normal, self()
        ),
        {ProjSup, Coord, Scheduler} = start_project(<<"sched-2">>),
        TaskPid = wait_for_task(Coord, <<"task-1">>),
        wait_until(fun() ->
            #{pending := Pending} = loom_code_scheduler:status(Scheduler),
            map_size(Pending) =:= 1
        end),
        ?assertEqual(ready, (loom_code_task:get_task(TaskPid))#task.status),
        ok = loom_code_capacity_manager:release(Blocker),
        wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= validating end),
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
        {ok, ProjSup} = loom_code_project_sup:start_link(Project, [Task], Options),
        Coord = find_child(ProjSup, loom_code_project_coordinator),
        TaskPid = wait_for_task(Coord, <<"task-validation">>),
        wait_until(fun() -> (loom_code_task:get_task(TaskPid))#task.status =:= reviewing end),
        [Validation] = (loom_code_task:get_task(TaskPid))#task.validation_history,
        ?assertEqual(succeeded, maps:get(status, Validation)),
        unlink(ProjSup),
        exit(ProjSup, shutdown)
    end).

scheduler_kills_orphaned_validation_job_on_coordinator_crash_test() ->
    with_runtime(fun() ->
        ProjectId = <<"sched-validation-crash">>,
        Project = #project{id = ProjectId, requested_by = <<"scheduler-test">>},
        Task = #task{id = <<"task-validation-crash">>, project_id = ProjectId, dependencies = []},
        Parent = self(),
        Options = #{
            scheduler_enabled => true,
            worker_adapter => ?MODULE,
            validation_enabled => true,
            validation_commands => [#{name => test, command => "block", args => []}],
            validation_options => #{runtime => ?MODULE, runtime_options => #{parent => Parent}}
        },
        {ok, ProjSup} = loom_code_project_sup:start_link(Project, [Task], Options),
        Coord = find_child(ProjSup, loom_code_project_coordinator),
        Scheduler = find_child(ProjSup, loom_code_scheduler),
        _TaskPid = wait_for_task(Coord, <<"task-validation-crash">>),
        ValidatorPid = receive
            {validation_blocked, Pid} -> Pid
        after 2000 -> error(validation_not_started)
        end,
        ValidatorRef = monitor(process, ValidatorPid),
        %% A one_for_all restart of the project (triggered here by ending the
        %% scheduler, the same as any coordinator crash would) must take the
        %% in-flight validation job down with it instead of orphaning it.
        %% `shutdown` still kills this non-trapping gen_server immediately,
        %% without the verbose SASL crash report an untrappable `kill` would
        %% generate across a growing suite.
        exit(Scheduler, shutdown),
        receive
            {'DOWN', ValidatorRef, process, ValidatorPid, _Reason} -> ok
        after 2000 ->
            ?assert(false)
        end,
        %% Don't wait for a synchronous, full graceful stop here: the project
        %% just underwent a live one_for_all restart, and an unrelated,
        %% pre-existing shutdown-handling gap in the acceptance/repair/question
        %% coordinators (trapping exits without reacting to an ordinary
        %% shutdown signal) can otherwise leave a synchronous stop waiting out
        %% their 5s supervisor kill escalation.
        unlink(ProjSup),
        exit(ProjSup, shutdown)
    end).

queued_worker_budget_denial_is_visible_test() ->
    with_runtime(#{global_budget => 1}, fun() ->
        {granted, Ref} = loom_code_capacity_manager:request(<<"other">>, <<"busy">>, <<"operator">>, normal, self()),
        {Sup, C, Scheduler} = start_project(<<"queued-budget">>),
        try
            TaskPid = wait_for_task(C, <<"task-1">>),
            wait_until(fun() -> maps:get(queued, loom_code_capacity_manager:status()) =:= 1 end),
            ok = loom_code_capacity_manager:report_cost(<<"other">>, 1),
            ok = loom_code_capacity_manager:release(Ref),
            wait_until(fun() ->
                Pending = maps:get(pending, loom_code_scheduler:status(Scheduler)),
                maps:get(denied, maps:get(<<"task-1">>, Pending, #{}), undefined) =:= budget_exhausted
            end),
            ?assertEqual(ready, (loom_code_task:get_task(TaskPid))#task.status),
            ?assertEqual([], (loom_code_task:get_task(TaskPid))#task.execution_history),
            ?assertEqual(0, map_size(maps:get(active, loom_code_capacity_manager:status())))
        after unlink(Sup), gen_server:stop(Sup, shutdown, 5000) end
    end).

run(_TaskPackage, Options) ->
    case maps:get(forced_death, Options, false) of
        false -> ok;
        GuardPid -> report_guard_pid(Options, GuardPid)
    end,
    case maps:get(crash, Options, false) orelse maps:get(forced_death, Options, false) =/= false of
        true -> erlang:error(forced_worker_crash);
        false ->
            case maps:get(delay_ms, Options, undefined) of
                undefined -> ok;
                Delay -> timer:sleep(Delay)
            end
    end,
    {ok, #{summary => "worker complete"}}.

%% Fake loom_runtime backend: blocks forever so a test can catch the spawned
%% validation job mid-flight, without running any real OS process.
run("block", _Args, Options) ->
    maps:get(parent, Options) ! {validation_blocked, self()},
    receive never -> ok end.

%% Simulates loom_runtime_local reporting the guard's OS pid before a worker
%% that then dies abruptly, without spawning any real OS process.
report_guard_pid(Options, GuardPid) ->
    RuntimeOptions = maps:get(runtime_options, Options, #{}),
    case maps:get(guard_pid_fun, RuntimeOptions, undefined) of
        undefined -> ok;
        Fun -> Fun(GuardPid)
    end.

start_project(ProjectId) ->
    Project = #project{id = ProjectId, requested_by = <<"scheduler-test">>},
    Task = #task{id = <<"task-1">>, project_id = ProjectId, dependencies = []},
    Options = #{
        scheduler_enabled => true,
        worker_adapter => ?MODULE,
        worker_options => #{}
    },
    {ok, ProjSup} = loom_code_project_sup:start_link(Project, [Task], Options),
    Coord = find_child(ProjSup, loom_code_project_coordinator),
    Scheduler = find_child(ProjSup, loom_code_scheduler),
    {ProjSup, Coord, Scheduler}.

wait_for_task(Coord, TaskId) ->
    wait_until(fun() ->
        #{task_pids := Pids} = loom_code_project_coordinator:get_status(Coord),
        maps:is_key(TaskId, Pids)
    end),
    loom_code_project_coordinator:get_task_pid(Coord, TaskId).

find_child(Sup, Id) ->
    wait_until(fun() ->
        lists:keymember(Id, 1, supervisor:which_children(Sup))
    end),
    {Id, Pid, _, _} = lists:keyfind(Id, 1, supervisor:which_children(Sup)),
    Pid.

with_runtime(Test) -> with_runtime(#{}, Test).

with_runtime(CapacityOptions, Test) ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    stop_registered(loom_code_capacity_manager),
    {ok, CapacityPid} = loom_code_capacity_manager:start_link(maps:merge(#{max_workers => 1}, CapacityOptions)),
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
