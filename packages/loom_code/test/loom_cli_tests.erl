-module(loom_cli_tests).

-include_lib("eunit/include/eunit.hrl").

-export([submit/1, status/1, approve/2, projects/0, overview/0, task/1, cancel/3, resolve/3,
         intakes/0, intake/1, answer_intake/4, cancel_intake/2, acceptance/1, resolve_acceptance/4]).

acceptance_commands_bind_resolution_to_round_test() ->
    {ok, Detail} = loom_cli:run(["acceptance", "project-1"], ?MODULE),
    ?assertMatch(#{<<"round">> := 2}, json:decode(Detail)),
    {ok, Resolved} = loom_cli:run(["acceptance-resolve", "project-1", "2", "retry"], ?MODULE),
    ?assertMatch(#{<<"project_id">> := <<"project-1">>, <<"round">> := 2, <<"action">> := <<"retry">>}, json:decode(Resolved)),
    ?assertEqual({error, invalid_acceptance_round},
        loom_cli:run(["acceptance-resolve", "project-1", "2oops", "retry"], ?MODULE)),
    ?assertEqual({error, usage}, loom_cli:run(["acceptance-resolve", "project-1", "2", "accept"], ?MODULE)).

acceptance(Id) -> {ok, #{project_id => Id, round => 2}}.
resolve_acceptance(Id, Round, Action, Actor) ->
    {ok, #{project_id => Id, round => Round, action => Action, actor => Actor}}.

intake_commands_preserve_round_and_identity_test() ->
    Previous = os:getenv("LOOM_APPROVED_BY"),
    true = os:putenv("LOOM_APPROVED_BY", "alice"),
    try
        {ok, AnswerJson} = loom_cli:run(["intake-answer", "intake-1", "2", "Keep behavior"], ?MODULE),
        ?assertMatch(#{<<"round">> := 2, <<"actor">> := <<"alice">>}, json:decode(AnswerJson)),
        ?assertEqual({error, invalid_intake_round}, loom_cli:run(["intake-answer", "intake-1", "2oops", "x"], ?MODULE)),
        ?assertEqual({error, invalid_intake_round}, loom_cli:run(["intake-answer", "intake-1", "0", "x"], ?MODULE)),
        {ok, Listed} = loom_cli:run(["intakes"], ?MODULE),
        ?assertMatch([#{<<"intake_id">> := <<"intake-1">>}], json:decode(Listed)),
        {ok, _} = loom_cli:run(["intake", "intake-1"], ?MODULE),
        {ok, Cancelled} = loom_cli:run(["intake-cancel", "intake-1"], ?MODULE),
        ?assertMatch(#{<<"status">> := <<"cancelled">>}, json:decode(Cancelled))
    after restore_env("LOOM_APPROVED_BY", Previous) end.

submit_formats_pending_intake_test() ->
    Path = temp_path(),
    ok = file:write_file(Path, <<"Clarify intake">>),
    try
        {ok, Output} = loom_cli:run(["submit", Path], ?MODULE),
        ?assertMatch(#{<<"status">> := <<"awaiting_clarification">>}, json:decode(Output))
    after file:delete(Path) end.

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

tui_command_emits_snapshot_without_a_terminal_test() ->
    {ok, Output} = loom_cli:run(["tui"], ?MODULE),
    ?assert(binary:match(Output, <<"Loom TUI">>) =/= nomatch),
    ?assert(binary:match(Output, <<"PROJECTS">>) =/= nomatch),
    ?assert(binary:match(Output, <<"project-1">>) =/= nomatch).

invalid_arguments_return_usage_test() ->
    ?assertEqual({error, usage}, loom_cli:run(["status"], ?MODULE)),
    {ok, Help} = loom_cli:run(["--help"], ?MODULE),
    ?assert(string:find(Help, "loom-code submit") =/= nomatch).

missing_objective_returns_read_error_test() ->
    ?assertMatch(
        {error, {objective_read_failed, _, enoent}},
        loom_cli:run(["submit", "/tmp/loom-objective-that-does-not-exist.md"], ?MODULE)
    ).

submit(<<"Clarify intake">>) -> intake(<<"intake-1">>);
submit(Markdown) ->
    ?assert(binary:match(Markdown, <<"Ship it">>) =/= nomatch),
    {ok, #{project_id => <<"project-1">>, task_count => 2}}.

intakes() -> {ok, [#{intake_id => <<"intake-1">>}]}.
intake(Id) -> {ok, #{intake_id => Id, status => awaiting_clarification, round => 2}}.
answer_intake(Id, Round, Answer, Actor) -> {ok, #{intake_id => Id, round => Round, answer => Answer, actor => Actor}}.
cancel_intake(Id, Actor) -> {ok, #{intake_id => Id, status => cancelled, actor => Actor}}.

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

overview() ->
    {ok, #{
        system => #{status => healthy},
        capacity => #{active_count => 1, max_workers => 4, queued => 0},
        attention => [],
        projects => [#{
            id => <<"project-1">>, status => active, requested_by => <<"team-a">>,
            progress => 50, completed_count => 1, task_count => 2,
            state_counts => #{running => 1, completed => 1}
        }],
        executions => [],
        events => []
    }}.

task(TaskId) -> {ok, #{task => #{id => TaskId, available_actions => []}, executions => []}}.

cancel(TaskId, Actor, Reason) -> {ok, #{task_id => TaskId, actor => Actor, reason => Reason}}.

resolve(TaskId, Resolution, Actor) -> {ok, #{task_id => TaskId, resolution => Resolution, actor => Actor}}.

temp_path() ->
    filename:join("/tmp", "loom-cli-" ++ integer_to_list(erlang:unique_integer([positive])) ++ ".md").

restore_env(Name, false) -> os:unsetenv(Name);
restore_env(Name, Value) -> os:putenv(Name, Value).
