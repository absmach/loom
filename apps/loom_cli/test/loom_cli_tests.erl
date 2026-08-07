-module(loom_cli_tests).

-include_lib("eunit/include/eunit.hrl").

-export([submit/1, status/1, approve/2, projects/0]).

submit_reads_objective_and_formats_result_test() ->
    Path = temp_path(),
    ok = file:write_file(Path, <<"# Objective\nShip it.\n">>),
    try
        {ok, Output} = loom_cli:run(["submit", Path], ?MODULE),
        ?assertEqual(<<"Submitted project project-1 (2 tasks).">>, Output)
    after
        ok = file:delete(Path)
    end.

status_formats_project_and_tasks_test() ->
    {ok, Output} = loom_cli:run(["status", "project-1"], ?MODULE),
    ?assert(binary:match(Output, <<"Project project-1: active">>) =/= nomatch),
    ?assert(binary:match(Output, <<"project-1/root  ready  Root task">>) =/= nomatch).

approve_uses_operator_identity_test() ->
    Previous = os:getenv("LOOM_APPROVED_BY"),
    true = os:putenv("LOOM_APPROVED_BY", "alice"),
    try
        {ok, Output} = loom_cli:run(["approve", "project-1/root"], ?MODULE),
        ?assertEqual(<<"Approved task project-1/root as alice.">>, Output),
        receive
            {approved, <<"project-1/root">>, <<"alice">>} -> ok
        after 100 -> error(approval_not_received)
        end
    after
        restore_env("LOOM_APPROVED_BY", Previous)
    end.

projects_formats_rows_test() ->
    {ok, Output} = loom_cli:run(["projects"], ?MODULE),
    ?assertEqual(<<"project-1  active  team-a\nproject-2  completed  team-b">>, Output).

invalid_arguments_return_usage_test() ->
    ?assertEqual({error, usage}, loom_cli:run(["status"], ?MODULE)),
    {ok, Help} = loom_cli:run(["--help"], ?MODULE),
    ?assert(string:find(Help, "loom submit") =/= nomatch).

missing_objective_returns_read_error_test() ->
    ?assertMatch(
        {error, {objective_read_failed, _, enoent}},
        loom_cli:run(["submit", "/tmp/loom-objective-that-does-not-exist.md"], ?MODULE)
    ).

submit(Markdown) ->
    ?assert(binary:match(Markdown, <<"Ship it">>) =/= nomatch),
    {ok, #{project_id => <<"project-1">>, task_count => 2}}.

status(<<"project-1">>) ->
    {ok, #{
        project => #{id => <<"project-1">>, status => active, requested_by => <<"team-a">>},
        tasks => [#{id => <<"project-1/root">>, status => ready, title => <<"Root task">>}]
    }}.

approve(TaskId, ApprovedBy) ->
    self() ! {approved, TaskId, ApprovedBy},
    ok.

projects() ->
    {ok, [
        #{id => <<"project-1">>, status => active, requested_by => <<"team-a">>},
        #{id => <<"project-2">>, status => completed, requested_by => <<"team-b">>}
    ]}.

temp_path() ->
    filename:join("/tmp", "loom-cli-" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".md").

restore_env(Name, false) -> os:unsetenv(Name);
restore_env(Name, Value) -> os:putenv(Name, Value).
