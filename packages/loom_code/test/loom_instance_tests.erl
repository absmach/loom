-module(loom_instance_tests).
-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").
-export([run/2, notify/2]).

isolated_workflows_test_() -> {timeout, 30, fun isolated_workflows/0}.
isolated_workflows() ->
    Globals = global_services(),
    Legacy = ets:whereis(projects),
    with_instances(fun(A, B) ->
        ?assertEqual(Globals, global_services()),
        ?assertEqual(Legacy, ets:whereis(projects)),
        DA = loom_code_instance:dependencies(A), DB = loom_code_instance:dependencies(B),
        SA = loom_code_services:store(DA), SB = loom_code_services:store(DB),
        CA = loom_code_services:context(DA), CB = loom_code_services:context(DB),
        {ok, PA} = start_project(A, <<"a">>),
        {ok, PB} = start_project(B, <<"b">>),
        {WA, TA, EA} = worker(<<"a">>),
        {WB, TB, EB} = worker(<<"b">>),
        ?assertEqual({error, unauthorized}, loom_context:call(CB, TA, <<"tools/list">>, #{})),
        ?assertEqual({error, unauthorized}, loom_context:call(CA, TB, <<"tools/list">>, #{})),
        {ok, ARead} = loom_context:call(CA, TA, <<"loom_read_context">>, #{}),
        ?assertEqual(<<"task a">>, maps:get(title, ARead)),
        {_, McpOptions} = loom_mcp_config:configure(loom_adapter_claude, ["fixture prompt"],
            #{context_server => CA, runtime_options => #{env => #{"LOOM_MCP_CONTEXT_PID" => "stale"}}},
            "/unused/fixture-command", TA, [], "fixture suffix"),
        McpEnv = maps:get(env, maps:get(runtime_options, McpOptions)),
        RouteA = list_to_binary(maps:get("LOOM_MCP_CONTEXT_PID", McpEnv)),
        ?assertEqual(list_to_binary(pid_to_list(loom_code_services:resolve(CA))), RouteA),
        ?assertMatch({ok, _}, loom_context:call_routed(RouteA, TA, <<"tools/list">>, #{})),
        ?assertEqual({error, unauthorized}, loom_context:call_routed(RouteA, TB, <<"tools/list">>, #{})),
        ?assertEqual({error, invalid_context_route}, loom_context:call_routed(<<"invalid">>, TA, <<"tools/list">>, #{})),
        ?assertEqual({error, service_unavailable}, loom_context:call_routed(
            list_to_binary(pid_to_list(self())), TA, <<"tools/list">>, #{})),
        Args = #{<<"question">> => <<"Continue?">>, <<"blocking">> => true,
            <<"idempotency_key">> => <<"same-key">>},
        {ok, #{id := QuestionB}} = loom_context:call(CB, TB, <<"loom_ask_question">>, Args),
        ?assertEqual([], loom_context:requests(CA, <<"same-project">>)),
        ?assertEqual({error, request_not_found}, loom_context:resolve(CA, QuestionB, <<"yes">>, <<"host">>)),
        WA ! finish,
        TaskA = task_pid(PA), TaskB = task_pid(PB),
        await(fun() -> task_status(TaskA) =:= validating end),
        ?assertEqual(running, task_status(TaskB)),
        finish_review(TaskA),
        await(fun() -> (get_project(SA))#project.status =:= completed end),
        await(fun() -> length(loom_code_store:list(SA, notifications)) =:= 1 end),
        [NA] = loom_code_store:list(SA, notifications),
        ?assertEqual(<<"a">>, NA#notification.recipient),
        ?assertEqual(<<"task a">>, maps:get(title, hd(maps:get(tasks, NA#notification.content)))),
        WB ! finish,
        await(fun() -> task_status(TaskB) =:= waiting_for_context end),
        {ok, _} = loom_context:resolve(CB, QuestionB, <<"yes">>, <<"host">>),
        loom_code_task:context_resolved(TaskB),
        {WB2, _, _} = worker(<<"b">>),
        ok = await_cost(DA, 2),
        ok = await_cost(DB, 2),
        %% A sibling service failure replaces A's entire service tree, but its
        %% supervisor-owned ETS tables and B's active worker survive.
        OldContext = loom_code_services:resolve(CA),
        OldCapacity = loom_code_services:resolve(maps:get(capacity_manager, DA)),
        exit(OldContext, kill),
        await(fun() -> loom_code_services:resolve(CA) =/= OldContext end),
        await(fun() -> loom_code_services:resolve(maps:get(capacity_manager, DA)) =/= OldCapacity end),
        ?assert(is_process_alive(WB2)),
        ?assertEqual({error, service_unavailable}, loom_context:call_routed(RouteA, TA, <<"tools/list">>, #{})),
        ?assertEqual({error, unauthorized}, loom_context:call(CA, TA, <<"tools/list">>, #{})),
        ?assertEqual(2, maps:get(<<"same-project">>, maps:get(costs,
            loom_code_capacity_manager:status(loom_code_services:resolve(maps:get(capacity_manager, DA)))))),
        ?assertEqual(completed, (get_project(SA))#project.status),
        {ok, StoredEA} = loom_code_store:get(SA, executions, EA),
        {ok, StoredEB} = loom_code_store:get(SB, executions, EB),
        ?assertEqual(<<"a">>, maps:get(summary, StoredEA#execution.result)),
        ?assertEqual(<<"b">>, maps:get(summary, StoredEB#execution.result)),
        WB2 ! finish,
        await(fun() -> task_status(TaskB) =:= validating end),
        finish_review(TaskB),
        await(fun() -> (get_project(SB))#project.status =:= completed end),
        ?assertEqual([], loom_context:pending(CB, <<"same-task">>)),
        stop(A),
        ?assertError(badarg, loom_code_store:list(SA, projects)),
        ?assertEqual(completed, (get_project(SB))#project.status),
        ?assert(is_process_alive(loom_code_services:resolve(CB)))
    end).

scoped_cancellation_test_() -> {timeout, 15, fun() -> with_instances(fun(A, B) ->
    {ok, PA} = start_project(A, <<"a">>), {ok, PB} = start_project(B, <<"b">>),
    {_, _, EA} = worker(<<"a">>), {WB, TB, EB} = worker(<<"b">>),
    {loom_code_scheduler, Scheduler, _, _} = lists:keyfind(loom_code_scheduler, 1, supervisor:which_children(PA)),
    ok = loom_code_scheduler:cancel(Scheduler, <<"same-task">>, <<"host">>, <<"stop a">>),
    await(fun() -> task_status(task_pid(PA)) =:= cancelled end),
    DA = loom_code_instance:dependencies(A), DB = loom_code_instance:dependencies(B),
    {ok, AExecution} = loom_code_store:get(loom_code_services:store(DA), executions, EA),
    {ok, BExecution} = loom_code_store:get(loom_code_services:store(DB), executions, EB),
    ?assertEqual(cancelled, AExecution#execution.status),
    ?assertEqual(running, BExecution#execution.status),
    ?assertEqual(running, task_status(task_pid(PB))),
    ?assert(is_process_alive(WB)),
    ?assertMatch({ok, _}, loom_context:call(loom_code_services:context(DB), TB, <<"tools/list">>, #{}))
end) end}.

invalid_configuration_test() ->
    lists:foreach(fun(Options) ->
        ?assertEqual({error, invalid_instance_options}, loom_code_instance:start_link(Options))
    end, [#{}, #{id => <<255>>}, #{id => <<"a">>, extra => true},
        #{id => <<"a">>, capacity => #{max_workers => 0}},
        #{id => <<"a">>, capacity => #{global_budget => -1}},
        #{id => <<"a">>, capacity => #{store => default}},
        #{id => <<"a">>, notification => #{store => default}},
        #{id => <<"a">>, storage => postgres}]).

library_startup_preserves_store_test() ->
    %% Starting library applications must not initialize or reset the standalone
    %% store. The sentinel is owned by this fixture's process.
    Previous = application:get_env(loom_code_store, backend),
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init(),
    Project = #project{id = <<"library-sentinel">>},
    ok = loom_code_store:put(projects, Project),
    {ok, Started} = application:ensure_all_started(loom_core),
    try
        ?assertEqual({ok, Project}, loom_code_store:get(projects, <<"library-sentinel">>))
    after
        [application:stop(App) || App <- lists:reverse(Started)],
        case Previous of {ok, Value} -> application:set_env(loom_code_store, backend, Value);
            undefined -> application:unset_env(loom_code_store, backend) end
    end.

durable_instance_recovery_test_() -> {timeout, 30, fun() -> with_mnesia(fun durable_recovery/0) end}.
durable_recovery() ->
    {ok, SA} = loom_code_store:open(<<"durable-a">>),
    {ok, SB} = loom_code_store:open(<<"durable-b">>),
    P = #project{id = <<"same-project">>, status = active},
    T = #task{id = <<"same-task">>, project_id = <<"same-project">>, status = running},
    Q = #context_item{id = <<"same-question">>, project_id = <<"same-project">>,
        task_id = <<"same-task">>, kind = question, blocking = true, status = pending,
        recipient = planner, planner_status = running},
    ok = loom_code_store:put(SA, projects, P),
    ok = loom_code_store:put(SB, projects, P),
    ok = loom_code_store:put(SA, tasks, T),
    ok = loom_code_store:put(SB, tasks, T#task{status = ready}),
    ok = loom_code_store:put(SA, context_items, Q),
    ok = loom_code_store:put(SB, context_items, Q#context_item{planner_status = unattempted, recipient = operator}),
    O = #{profile => coding, storage => mnesia, notification => #{adapter => ?MODULE}},
    {ok, A} = loom_code_instance:start_link(O#{id => <<"durable-a">>}), unlink(A),
    {ok, B} = loom_code_instance:start_link(O#{id => <<"durable-b">>}), unlink(B),
    try
        await(fun() -> length(loom_code_instance:projects(A)) =:= 1 andalso length(loom_code_instance:projects(B)) =:= 1 end),
        await(fun() -> {ok, AT} = loom_code_store:get(SA, tasks, <<"same-task">>), AT#task.status =:= escalated_for_human_review end),
        {ok, BT} = loom_code_store:get(SB, tasks, <<"same-task">>),
        ?assertEqual(ready, BT#task.status),
        await(fun() -> {ok, AQ} = loom_code_store:get(SA, context_items, <<"same-question">>), AQ#context_item.planner_status =:= escalated end),
        {ok, BQ} = loom_code_store:get(SB, context_items, <<"same-question">>),
        ?assertEqual(unattempted, BQ#context_item.planner_status),
        ok = loom_code_capacity_manager:report_cost(loom_code_instance:service(A, loom_code_capacity_manager), <<"same-project">>, 7),
        Counter = loom_code_store:next_event_id(SA),
        stop(A),
        ?assert(is_process_alive(loom_code_instance:service(B, loom_context))),
        {ok, A2} = loom_code_instance:start_link(O#{id => <<"durable-a">>}), unlink(A2),
        try
            ok = await_cost(loom_code_instance:dependencies(A2), 7),
            ?assert(loom_code_store:next_event_id(SA) > Counter),
            ?assertEqual(#{}, maps:get(costs, loom_code_capacity_manager:status(loom_code_instance:service(B, loom_code_capacity_manager))))
        after stop(A2) end
    after stop(A), stop(B) end,
    %% Orderly storage restart must reload the same scoped histories.
    ok = application:stop(mnesia),
    {ok, A3} = loom_code_instance:start_link(O#{id => <<"durable-a">>}), unlink(A3),
    try
        ok = await_cost(loom_code_instance:dependencies(A3), 7),
        ?assertEqual(1, length(loom_code_store:list(SA, cost_ledger))),
        ?assertEqual([], loom_code_store:list(SB, cost_ledger))
    after stop(A3) end.

with_mnesia(Fun) ->
    OldDir = application:get_env(mnesia, dir),
    WasRunning = lists:keymember(mnesia, 1, application:which_applications()),
    _ = application:stop(mnesia),
    Dir = filename:join("/tmp", "loom-instance-" ++ integer_to_list(erlang:system_time(nanosecond))),
    ok = filelib:ensure_dir(filename:join(Dir, ".keep")),
    ok = application:set_env(mnesia, dir, Dir),
    try Fun()
    after
        application:stop(mnesia),
        case OldDir of {ok, Value} -> application:set_env(mnesia, dir, Value);
            undefined -> application:unset_env(mnesia, dir) end,
        case WasRunning of true -> application:ensure_all_started(mnesia); false -> ok end,
        file:del_dir_r(Dir)
    end.

%% A deterministic, explicitly signalled worker. No shell, model or repository.
run(_Task, Options) ->
    Context = loom_code_services:context(Options),
    ExecutionId = maps:get(execution_id, Options),
    {ok, Token} = loom_context:issue(Context, ExecutionId, self(), 30000),
    Marker = maps:get(marker, Options),
    maps:get(test_pid, Options) ! {worker, Marker, self(), Token, ExecutionId},
    receive finish -> {ok, #{summary => Marker, cost => 2}}
    after 20000 -> {error, fixture_timeout} end.
notify(_Package, _Options) -> ok.

with_instances(Fun) ->
    {ok, A} = loom_code_instance:start_link(options(<<"instance-a">>, <<"a">>)), unlink(A),
    {ok, B} = loom_code_instance:start_link(options(<<"instance-b">>, <<"b">>)), unlink(B),
    try Fun(A, B) after stop(A), stop(B) end.
options(Id, Marker) ->
    #{id => Id, profile => coding, storage => ets, capacity => #{max_workers => 1},
        notification => #{adapter => ?MODULE},
        project_options => #{scheduler_enabled => true, worker_adapter => ?MODULE,
            worker_options => #{test_pid => self(), marker => Marker}}}.
start_project(Instance, Marker) ->
    Project = #project{id = <<"same-project">>, requested_by = Marker},
    Task = #task{id = <<"same-task">>, project_id = <<"same-project">>,
        title = <<"task ", Marker/binary>>, description = <<"deterministic fixture">>, dependencies = []},
    loom_code_instance:start_project(Instance, Project, [Task]).
worker(Marker) ->
    receive {worker, Marker, Pid, Token, Id} -> {Pid, Token, Id}
    after 3000 -> error({worker_not_started, Marker}) end.
task_pid(ProjectSup) ->
    {loom_code_project_coordinator, C, _, _} = lists:keyfind(loom_code_project_coordinator, 1,
        supervisor:which_children(ProjectSup)),
    loom_code_project_coordinator:get_task_pid(C, <<"same-task">>).
task_status(Pid) -> (loom_code_task:get_task(Pid))#task.status.
get_project(Store) -> {ok, P} = loom_code_store:get(Store, projects, <<"same-project">>), P.
finish_review(Task) ->
    ok = loom_code_task:validation_result(Task, succeeded),
    ok = loom_code_task:review_result(Task, accept).
await_cost(Deps, Expected) ->
    Capacity = loom_code_services:resolve(maps:get(capacity_manager, Deps)),
    await(fun() -> maps:get(<<"same-project">>, maps:get(costs, loom_code_capacity_manager:status(Capacity)), 0) =:= Expected end),
    ok.
global_services() -> [{Name, whereis(Name)} || Name <- [loom_context, loom_code_capacity_manager,
    loom_code_notification_service, loom_code_project_sup_sup, loom_planner]].
stop(Pid) -> case is_process_alive(Pid) of true -> gen_server:stop(Pid, shutdown, 5000); false -> ok end.
await(Fun) -> await(Fun, 300).
await(_, 0) -> error(await_timeout);
await(Fun, N) ->
    case try Fun() catch exit:_ -> false; error:_ -> false end of
        true -> ok;
        false -> timer:sleep(10), await(Fun, N - 1)
    end.
