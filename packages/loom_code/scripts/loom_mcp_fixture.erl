%% Test-only communication fixture. Live workers are real Claude CLI sessions;
%% the reviewer checks stored communication evidence, not coding quality.
-module(loom_mcp_fixture).
-include_lib("loom_code/include/loom_code_store.hrl").
-export([start/0, run/2, review/2]).

start() ->
    application:load(loom_code), application:set_env(loom_code, capacity, #{max_workers => 1}),
    {ok, _} = application:ensure_all_started(loom_code),
    Project = #project{id = <<"mcp-fixture">>, requested_by = <<"fixture-operator">>,
        objective_document = <<"Demonstrate scoped MCP communication">>, created_at = erlang:system_time(second)},
    ok = loom_code_store:put(projects, Project),
    case os:getenv("LOOM_MCP_LIVE", "0") of
        "1" -> live(Project);
        _ -> wire(Project)
    end,
    loop().

wire(Project) ->
    Tokens = maps:from_list([begin
        TaskId = atom_to_binary(Label),
        Task = #task{id = TaskId, project_id = Project#project.id, status = running,
            title = <<"MCP fixture">>, description = <<"Protocol test">>, base_commit = revision()},
        ok = loom_code_store:put(tasks, Task),
        E = #execution{id = TaskId, task_id = TaskId, project_id = Project#project.id, status = running},
        ok = loom_code_store:put(executions, E),
        {ok, Token} = loom_context:issue(TaskId, self(), 600000), {Label, Token}
    end || Label <- [producer, consumer]]),
    {ok, Snapshot} = loom_repository_context:open(#{repo_path => os:getenv("LOOM_MCP_REPO")}),
    {ok, PlanningToken} = loom_context:issue_planning(Snapshot, self(), #{}),
    Path = filename:join(os:getenv("LOOM_MCP_WORKSPACE"), "scopes.json"),
    ok = file:write_file(Path, json:encode(Tokens#{planning => PlanningToken})), ok = file:change_mode(Path, 8#600).

live(Project) ->
    A = #task{id = <<"producer">>, project_id = Project#project.id, title = <<"Publish interface finding and clarify">>,
        description = <<"Communication diagnostic only; no file changes. Read Loom context first. "
            "If your task has no resolved question, publish a finding with summary exactly 'Interface uses version 1.' "
            "and source_revision from baseline_revision, then ask the blocking question 'May dependent worker use interface version 1?' "
            "with idempotency_key 'interface-question'. Finish your turn after receiving pending. "
            "If that question is already resolved, read the answer and finish without asking again.">>,
        acceptance_criteria = [<<"Finding recorded and blocking question resolved">>]},
    B = #task{id = <<"consumer">>, project_id = Project#project.id, dependencies = [<<"producer">>],
        title = <<"Consume predecessor finding">>, description = <<"Communication diagnostic only; no file changes. "
            "Read Loom context and find the predecessor's interface finding and resolved question. "
            "Only after reading both, publish a finding with summary exactly 'Confirmed interface version 1 after operator approval.' "
            "using the baseline_revision and idempotency_key 'acknowledgement'. Finish your turn.">>,
        acceptance_criteria = [<<"Acknowledgement references the shared finding and resolution">>]},
    Options = #{repo_path => os:getenv("LOOM_MCP_REPO"),
        worktrees_root => filename:join(os:getenv("LOOM_MCP_WORKSPACE"), "worktrees"),
        scheduler_enabled => true, worker_adapter => ?MODULE,
        worker_options => #{timeout_ms => 120000,
            mcp => #{command => os:getenv("LOOM_MCP_CLI")},
            extra_args => ["--strict-mcp-config", "--tools", "", "--max-turns", "8"]},
        validation_enabled => true, validation_commands => [],
        review_enabled => true, review_adapter => ?MODULE, merge_enabled => false},
    {ok, _} = loom_code_project_sup_sup:start_project(Project, [A,B], Options).

run(Package, Options) ->
    LogPath = filename:join(os:getenv("LOOM_MCP_WORKSPACE"), binary_to_list(maps:get(task_id, Package)) ++ ".log"),
    Runtime = maps:get(runtime_options, Options, #{}),
    ExistingLog = maps:get(log_fun, Runtime, fun(_) -> ok end),
    Log = fun(Data) -> file:write_file(LogPath, Data, [append]), ExistingLog(Data) end,
    loom_adapter_claude:run(Package#{completion_requirements =>
        <<"Complete the communication checks only. No file changes or Git commit are required.">>},
        Options#{runtime_options => Runtime#{log_fun => Log}}).

review(#{task_id := TaskId}, _) ->
    Items = loom_code_store:list(context_items),
    Finding = case TaskId of <<"producer">> -> <<"Interface uses version 1.">>;
                            _ -> <<"Confirmed interface version 1 after operator approval.">> end,
    Found = lists:any(fun(I) -> I#context_item.task_id =:= TaskId andalso I#context_item.kind =:= finding
        andalso maps:get(<<"summary">>, I#context_item.data, undefined) =:= Finding end, Items),
    Resolved = lists:any(fun(I) -> I#context_item.task_id =:= <<"producer">> andalso
        I#context_item.kind =:= question andalso I#context_item.status =:= resolved end, Items),
    Verdict = case Found andalso Resolved of true -> accept; false -> revision_required end,
    {ok, #{verdict => Verdict, feedback => <<"Deterministic communication evidence check">>, findings => []}}.

revision() -> unicode:characters_to_binary(os:getenv("LOOM_MCP_REVISION")).
loop() ->
    {ok, Snapshot} = loom_code_api:status(<<"mcp-fixture">>),
    Path = filename:join(os:getenv("LOOM_MCP_WORKSPACE"), "snapshot.json"),
    ok = file:write_file(Path ++ ".new", json:encode(safe(Snapshot))),
    ok = file:rename(Path ++ ".new", Path), timer:sleep(200), loop().
safe(M) when is_map(M) -> maps:map(fun(_, V) -> safe(V) end, M);
safe(L) when is_list(L) -> [safe(V) || V <- L];
safe(V) when is_tuple(V); is_pid(V); is_reference(V); is_function(V) -> iolist_to_binary(io_lib:format("~tp", [V]));
safe(V) -> V.
