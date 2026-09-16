-module(loom_validation_tests).

-include_lib("eunit/include/eunit.hrl").
-include("loom_code_store.hrl").

runs_commands_in_order_test() ->
    Task = #task{id = <<"validation-1">>, worktree = "/tmp"},
    Commands = [
        #{name => build, command => "sh", args => ["-c", "printf build"]},
        #{name => test, command => "sh", args => ["-c", "printf test"]}
    ],
    {ok, Result} = loom_validation:run(Task, Commands, #{}),
    ?assertEqual(succeeded, maps:get(status, Result)),
    [Build, Test] = maps:get(commands, Result),
    ?assertEqual(build, maps:get(name, Build)),
    ?assertEqual("build", maps:get(output, maps:get(runtime, Build))),
    ?assertEqual(test, maps:get(name, Test)).

fails_fast_by_default_test() ->
    Task = #task{id = <<"validation-2">>},
    Commands = [
        {"sh", ["-c", "exit 4"]},
        {"sh", ["-c", "printf should-not-run"]}
    ],
    {error, Result} = loom_validation:run(Task, Commands, #{}),
    ?assertEqual(failed, maps:get(status, Result)),
    ?assertEqual(1, length(maps:get(commands, Result))).

can_collect_all_failures_test() ->
    Task = #task{id = <<"validation-3">>},
    Commands = [
        {"sh", ["-c", "exit 1"]},
        {"sh", ["-c", "printf still-ran"]}
    ],
    {error, Result} = loom_validation:run(Task, Commands, #{fail_fast => false}),
    [Failed, Succeeded] = maps:get(commands, Result),
    ?assertEqual(failed, maps:get(status, Failed)),
    ?assertEqual(succeeded, maps:get(status, Succeeded)).

validation_success_advances_task_and_records_event_test() ->
    setup_store(),
    {ok, TaskPid} = validating_task(<<"validation-success">>),
    {ok, Result} = loom_validation:validate_task(TaskPid, [{"sh", ["-c", "exit 0"]}], #{}),
    Task = loom_code_task:get_task(TaskPid),
    ?assertEqual(reviewing, Task#task.status),
    [History] = Task#task.validation_history,
    ?assertEqual(succeeded, maps:get(status, History)),
    ?assertEqual(Result, maps:get(result, History)),
    EventTypes = [Event#event.type || Event <- loom_code_store:list_events(Task#task.project_id)],
    ?assert(lists:member(validation_succeeded, EventTypes)).

validation_failure_retries_and_records_result_test() ->
    setup_store(),
    {ok, TaskPid} = validating_task(<<"validation-failure">>),
    {error, Result} = loom_validation:validate_task(TaskPid, [{"sh", ["-c", "exit 2"]}], #{}),
    Task = loom_code_task:get_task(TaskPid),
    ?assertEqual(ready, Task#task.status),
    ?assertEqual(1, maps:get(attempts, Task#task.retry_policy)),
    [History] = Task#task.validation_history,
    ?assertEqual(failed, maps:get(status, History)),
    ?assertEqual(Result, maps:get(result, History)).

setup_store() ->
    application:set_env(loom_code_store, backend, loom_code_store_ets),
    ok = loom_code_store:init().

validating_task(Id) ->
    ProjectId = <<Id/binary, "-project">>,
    {ok, TaskPid} = loom_code_task:start_link(#task{id = Id, project_id = ProjectId}, undefined),
    ok = loom_code_task:mark_ready(TaskPid),
    ok = loom_code_task:start_running(TaskPid),
    ok = loom_code_task:complete_running(TaskPid, #{}),
    {ok, TaskPid}.
