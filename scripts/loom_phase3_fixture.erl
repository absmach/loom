%% Live-fixture adapters: only the initial graph and one validation failure are
%% deterministic. Repair, assessment, resumed coding and review use real Claude.
-module(loom_phase3_fixture).
-export([plan/2, run/2, replan/2, assess/2]).

plan(Objective, _Options) ->
    record("initial-objective.json", Objective),
    {ok, #{<<"tasks">> => [#{
        <<"id">> => <<"counter">>, <<"title">> => <<"Initialize counter">>,
        <<"description">> => <<"Change only counter.txt to exactly 1 followed by a newline. "
            "Do not add files or change README.md or verify.sh. Run sh verify.sh, "
            "then commit counter.txt on the assigned task branch.">>,
        <<"acceptance_criteria">> => [<<"counter.txt contains exactly 1 followed by a newline">>,
                                     <<"sh verify.sh succeeds">>],
        <<"dependencies">> => [], <<"expected_files">> => [<<"counter.txt">>]
    }]}}.

run(Package, Options) ->
    Initial = filename:basename(binary_to_list(maps:get(task_id, Package))) =:= "counter",
    Inject = os:getenv("LOOM_PHASE3_SCENARIO") =:= "repair" andalso Initial andalso
        maps:get(repair_instructions, Package, <<>>) =:= <<>> andalso
        not filelib:is_regular(path("injected-failure.json")),
    case Inject of
        true -> inject_validation_failure(Package, Options);
        false -> loom_adapter_claude:run(Package, Options)
    end.

inject_validation_failure(#{worktree := Repo}, Options) ->
    record("injected-failure.json", #{kind => controlled_validation_failure,
        description => <<"Initial fixture worker commits counter=2; the task requires counter=1">>}),
    ok = file:write_file(filename:join(Repo, "counter.txt"), <<"2\n">>),
    Runtime = #{cwd => Repo, timeout_ms => 10000,
                execution_id => maps:get(execution_id, Options, undefined)},
    {ok, _} = loom_runtime:run("git", ["add", "counter.txt"], Runtime),
    {ok, _} = loom_runtime:run("git", ["commit", "-m", "Inject controlled counter validation failure"], Runtime),
    {ok, #{summary => <<"Controlled fixture worker committed counter=2; validation must reject this">>,
           output => <<"Fixture injection: expected counter=1, committed counter=2\n">>, exit_status => 0}}.

replan(Package, Options) ->
    record("repair-package.json", Package),
    Result = loom_planner_adapter_claude:replan(Package, logged("repair.log", Options)),
    record("repair-result.json", Result),
    Result.

assess(Package, Options) ->
    Prefix = "acceptance-" ++ integer_to_list(maps:get(round, Package)),
    record(Prefix ++ "-package.json", Package),
    Result = loom_planner_adapter_claude:assess(Package, logged(Prefix ++ ".log", Options)),
    record(Prefix ++ "-result.json", Result),
    Result.

logged(Name, Options) ->
    Runtime = maps:get(runtime_options, Options, #{}),
    Options#{runtime_options => Runtime#{log_fun => fun(Data) ->
        file:write_file(path(Name), Data, [append]) end}}.
record(Name, Value) -> file:write_file(path(Name), json:encode(json_safe(Value))).
path(Name) -> filename:join(os:getenv("LOOM_PHASE3_EVIDENCE"), Name).
json_safe({ok, Value}) -> #{status => ok, result => json_safe(Value)};
json_safe({error, Value}) -> #{status => error, result => json_safe(Value)};
json_safe(M) when is_map(M) -> maps:map(fun(_, V) -> json_safe(V) end, M);
json_safe(L) when is_list(L) -> [json_safe(V) || V <- L];
json_safe(V) when is_tuple(V); is_pid(V); is_reference(V); is_function(V) ->
    iolist_to_binary(io_lib:format("~tp", [V]));
json_safe(V) -> V.
