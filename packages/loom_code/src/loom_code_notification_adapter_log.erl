-module(loom_code_notification_adapter_log).

-behaviour(loom_notification_adapter).

-export([notify/2, format/1]).

notify(Notification, _Options) ->
    logger:notice("~ts", [format(Notification)]),
    {ok, #{adapter => log}}.

format(Notification) ->
    Type = maps:get(type, Notification),
    ProjectId = maps:get(project_id, Notification),
    Recipient = maps:get(recipient, Notification, undefined),
    Content = maps:get(content, Notification, #{}),
    Lines = [
        io_lib:format("Loom ~p: project ~ts for ~ts", [Type, printable(ProjectId), printable(Recipient)]),
        ["Objective: ", printable(maps:get(objective_summary, Content, undefined))],
        ["Objective acceptance: ", format_acceptance(maps:get(objective_acceptance, Content, #{}))],
        ["Merged: ", format_items(maps:get(merged_branches, Content, []), fun format_merge/1)],
        ["Tasks: ", format_items(maps:get(tasks, Content, []), fun format_task/1)],
        ["Usage: ", format_usage(maps:get(cost_and_time, Content, #{}))],
        ["Escalations: ", format_items(maps:get(escalations, Content, []), fun format_escalation/1)]
    ],
    iolist_to_binary(lists:join("\n", Lines)).

format_acceptance(Acceptance) ->
    io_lib:format("~p (round ~p) ~ts", [maps:get(status, Acceptance, disabled),
        maps:get(round, Acceptance, 0), printable(maps:get(reason, Acceptance, <<>>))]).

format_merge(Merge) ->
    io_lib:format("~ts -> ~ts @ ~ts", [
        printable(maps:get(source_branch, Merge, undefined)),
        printable(maps:get(target_branch, Merge, undefined)),
        printable(maps:get(commit_sha, Merge, undefined))
    ]).

format_task(Task) ->
    io_lib:format("~ts [~p; executions=~B validations=~B reviews=~B]", [
        printable(maps:get(id, Task, undefined)),
        maps:get(status, Task, unknown),
        length(maps:get(execution_history, Task, [])),
        length(maps:get(validation_history, Task, [])),
        length(maps:get(review_history, Task, []))
    ]).

format_usage(Usage) ->
    Cost = maps:get(cost, Usage, #{}),
    io_lib:format("elapsed_seconds=~p cost_status=~p total=~p", [
        maps:get(elapsed_seconds, Usage, undefined),
        maps:get(status, Cost, unknown),
        maps:get(total, Cost, undefined)
    ]).

format_escalation(Escalation) ->
    io_lib:format("~ts [~p; resolved=~p]", [
        printable(maps:get(task_id, Escalation, undefined)),
        maps:get(status, Escalation, unknown),
        maps:get(resolved, Escalation, false)
    ]).

format_items([], _Formatter) ->
    "none";
format_items(Items, Formatter) ->
    lists:join(", ", [Formatter(Item) || Item <- Items]).

printable(undefined) -> <<"unknown">>;
printable(Value) when is_binary(Value) -> Value;
printable(Value) when is_list(Value) -> unicode:characters_to_binary(Value);
printable(Value) -> iolist_to_binary(io_lib:format("~p", [Value])).
