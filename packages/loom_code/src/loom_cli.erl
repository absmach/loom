-module(loom_cli).

-export([main/1, run/2, usage/0]).

main(["mcp"]) -> loom_mcp_stdio:run();
main(["tui"]) ->
    case loom_tui:run(loom_tui_rpc) of
        ok -> ok;
        {ok, <<>>} -> ok;
        {ok, Output} -> io:put_chars([Output, "\n"]);
        {error, Reason} ->
            io:put_chars(standard_error, ["Error: ", format_error(Reason), "\n"]),
            halt(1)
    end;
main(Arguments) ->
    case run(Arguments, loom_cli_rpc) of
        {ok, Output} ->
            io:put_chars([Output, "\n"]);
        {error, usage} ->
            io:put_chars(standard_error, [usage(), "\n"]),
            halt(2);
        {error, Reason} ->
            io:put_chars(standard_error, ["Error: ", format_error(Reason), "\n"]),
            halt(1)
    end.

run(["submit", Path], Backend) ->
    case file:read_file(Path) of
        {ok, Markdown} -> format_submit(Backend:submit(Markdown));
        {error, Reason} -> {error, {objective_read_failed, Path, Reason}}
    end;
run(["status", ProjectId], Backend) ->
    format_status(Backend:status(to_binary(ProjectId)));
run(["approve", TaskId], Backend) ->
    ApprovedBy = to_binary(os:getenv("LOOM_APPROVED_BY", os:getenv("USER", "unknown"))),
    format_approval(Backend:approve(to_binary(TaskId), ApprovedBy), to_binary(TaskId), ApprovedBy);
run(["projects"], Backend) ->
    format_projects(Backend:projects());
run(["acceptance", Id], Backend) -> format_json(Backend:acceptance(to_binary(Id)));
run(["acceptance-resolve", Id, RoundText, ActionText], Backend)
        when ActionText =:= "retry"; ActionText =:= "abandon" ->
    case string:to_integer(RoundText) of
        {Round, []} when Round > 0 ->
            Actor = to_binary(os:getenv("LOOM_APPROVED_BY", os:getenv("USER", "unknown"))),
            Action = case ActionText of "retry" -> retry; "abandon" -> abandon end,
            format_json(Backend:resolve_acceptance(to_binary(Id), Round, Action, Actor));
        _ -> {error, invalid_acceptance_round}
    end;
run(["intakes"], Backend) -> format_json(Backend:intakes());
run(["intake", Id], Backend) -> format_json(Backend:intake(to_binary(Id)));
run(["intake-answer", Id, RoundText, Answer], Backend) ->
    case string:to_integer(RoundText) of
        {Round, []} when Round > 0 ->
            Actor = to_binary(os:getenv("LOOM_APPROVED_BY", os:getenv("USER", "unknown"))),
            format_json(Backend:answer_intake(to_binary(Id), Round, to_binary(Answer), Actor));
        _ -> {error, invalid_intake_round}
    end;
run(["intake-cancel", Id], Backend) ->
    Actor = to_binary(os:getenv("LOOM_APPROVED_BY", os:getenv("USER", "unknown"))),
    format_json(Backend:cancel_intake(to_binary(Id), Actor));
run(["requests", ProjectId], Backend) ->
    format_json(Backend:context_requests(to_binary(ProjectId)));
run(["answer", Id, Answer], Backend) ->
    Actor = to_binary(os:getenv("LOOM_APPROVED_BY", os:getenv("USER", "unknown"))),
    format_json(Backend:answer(to_binary(Id), to_binary(Answer), Actor));
run(["tui"], Backend) ->
    loom_tui:snapshot(Backend);
run(["help"], _Backend) ->
    {ok, usage()};
run(["--help"], _Backend) ->
    {ok, usage()};
run([], _Backend) ->
    {error, usage};
run(_Arguments, _Backend) ->
    {error, usage}.

usage() ->
    "Usage:\n"
    "  loom-code submit <objective.md>\n"
    "  loom-code status <project-id>\n"
    "  loom-code approve <task-id>\n"
    "  loom-code projects\n"
    "  loom-code acceptance <project-id>\n"
    "  loom-code acceptance-resolve <project-id> <round> <retry|abandon>\n"
    "  loom-code intakes\n"
    "  loom-code intake <intake-id>\n"
    "  loom-code intake-answer <intake-id> <round> <answer>\n"
    "  loom-code intake-cancel <intake-id>\n"
    "  loom-code tui\n"
    "  loom-code requests <project-id>\n"
    "  loom-code answer <request-id> <answer>\n"
    "  loom-code mcp  (stdio; planning or execution scope supplied by Loom)".

format_json({ok, Value}) -> {ok, iolist_to_binary(json:encode(Value))};
format_json(Error) -> Error.

format_submit({ok, #{intake_id := _} = Intake}) -> format_json({ok, Intake});
format_submit({ok, Result}) ->
    ProjectId = get(Result, project_id, unknown),
    TaskCount = get(Result, task_count, unknown),
    {ok, iolist_to_binary(io_lib:format("Submitted project ~ts (~p tasks).", [printable(ProjectId), TaskCount]))};
format_submit({error, Reason}) ->
    {error, Reason}.

format_status({ok, Result}) ->
    Project = get(Result, project, #{}),
    Tasks = get(Result, tasks, []),
    Header = io_lib:format("Project ~ts: ~p", [
        printable(get(Project, id, unknown)),
        get(Project, status, unknown)
    ]),
    RequestedBy = ["Requested by: ", printable(get(Project, requested_by, unknown))],
    TaskLines = case Tasks of
        [] -> ["Tasks: none"];
        _ -> ["Tasks:" | [["  ", format_task(Task)] || Task <- Tasks]]
    end,
    Acceptance = get(Project, acceptance, #{status => disabled}),
    AcceptanceLines = case get(Acceptance, status, disabled) of
        disabled -> [];
        AStatus -> [io_lib:format("Objective acceptance: ~ts (round ~p) ~ts", [
            printable(AStatus), get(Acceptance, round, 0), printable(get(Acceptance, reason, <<>>))])]
    end,
    {ok, iolist_to_binary(lists:join("\n", [Header, RequestedBy] ++ AcceptanceLines ++ TaskLines))};
format_status({error, Reason}) ->
    {error, Reason}.

format_approval(ok, TaskId, ApprovedBy) ->
    approval_message(TaskId, ApprovedBy);
format_approval({ok, _Result}, TaskId, ApprovedBy) ->
    approval_message(TaskId, ApprovedBy);
format_approval({error, Reason}, _TaskId, _ApprovedBy) ->
    {error, Reason}.

approval_message(TaskId, ApprovedBy) ->
    {ok, iolist_to_binary(io_lib:format("Approved task ~ts as ~ts.", [
        printable(TaskId), printable(ApprovedBy)
    ]))}.

format_projects({ok, []}) ->
    {ok, <<"No projects.">>};
format_projects({ok, Projects}) ->
    Lines = [io_lib:format("~ts  ~p  ~ts", [
        printable(get(Project, id, unknown)),
        get(Project, status, unknown),
        printable(get(Project, requested_by, unknown))
    ]) || Project <- Projects],
    {ok, iolist_to_binary(lists:join("\n", Lines))};
format_projects({error, Reason}) ->
    {error, Reason}.

format_task(Task) ->
    io_lib:format("~ts  ~p  ~ts", [
        printable(get(Task, id, unknown)),
        get(Task, status, unknown),
        printable(get(Task, title, <<>>))
    ]).

format_error({objective_read_failed, Path, Reason}) ->
    iolist_to_binary(io_lib:format("cannot read ~ts: ~ts", [Path, file:format_error(Reason)]));
format_error({service_unavailable, Reason}) ->
    iolist_to_binary(io_lib:format("Loom service is unavailable (~p)", [Reason]));
format_error({distribution_failed, _Reason}) ->
    <<"cannot start the distributed CLI client; check local networking and EPMD">>;
format_error(Reason) ->
    iolist_to_binary(io_lib:format("~tp", [Reason])).

get(Map, Key, Default) when is_map(Map) ->
    maps:get(Key, Map, maps:get(atom_to_binary(Key), Map, Default));
get(_Value, _Key, Default) ->
    Default.

printable(Value) when is_binary(Value) -> Value;
printable(Value) when is_list(Value) -> unicode:characters_to_binary(Value);
printable(Value) when is_atom(Value) -> atom_to_binary(Value);
printable(Value) -> iolist_to_binary(io_lib:format("~p", [Value])).

to_binary(Value) when is_binary(Value) -> Value;
to_binary(Value) when is_list(Value) -> unicode:characters_to_binary(Value).
