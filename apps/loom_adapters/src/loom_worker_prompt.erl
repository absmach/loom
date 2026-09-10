%% Shared task instructions for local coding agents.
-module(loom_worker_prompt).
-export([build/1]).

build(TaskPackage) ->
    Lines = [
        "You are a Loom worker. Complete exactly this task in the provided worktree.",
        "",
        section("Assigned Worktree", maps:get(worktree, TaskPackage, "")),
        section("Assigned Branch", maps:get(branch, TaskPackage, "")),
        "Use the assigned worktree for all file operations and shell commands. "
        "Stay on its existing task branch; do not work in the main checkout.",
        section("Task", maps:get(title, TaskPackage, "")),
        section("Description", maps:get(description, TaskPackage, "")),
        section("Repair Instructions", maps:get(repair_instructions, TaskPackage, "")),
        section("Acceptance Criteria", format_list(maps:get(acceptance_criteria, TaskPackage, []))),
        section("Expected Files", format_list(maps:get(expected_files, TaskPackage, []))),
        section("Completion Requirements", maps:get(completion_requirements, TaskPackage, "Commit your changes on the task branch."))
    ],
    string:join([Line || Line <- Lines, Line =/= ""], "\n").

section(_Name, <<>>) ->
    "";
section(_Name, "") ->
    "";
section(Name, Value) ->
    Name ++ ":\n" ++ to_list(Value).

format_list([]) ->
    "";
format_list(Items) ->
    string:join(["- " ++ to_list(Item) || Item <- Items], "\n").

to_list(Value) when is_binary(Value) ->
    unicode:characters_to_list(Value);
to_list(Value) when is_atom(Value) ->
    atom_to_list(Value);
to_list(Value) when is_list(Value) ->
    Value.
