%% Worker adapter for OpenCode. The adapter prepares a textual worker
%% prompt from Loom's task package and delegates execution to loom_runtime.
%% The command/args are configurable so tests and local installations can
%% supply their exact CLI shape.
-module(loom_adapter_opencode).

-behaviour(loom_worker_adapter).

-export([run/2, build_prompt/1, default_args/1]).

run(TaskPackage, Options) when is_map(TaskPackage), is_map(Options) ->
    Command = maps:get(command, Options, "opencode"),
    Args = maps:get(args, Options, default_args(TaskPackage)),
    Runtime = maps:get(runtime, Options, loom_runtime),
    RuntimeOptions = runtime_options(TaskPackage, Options),
    case Runtime:run(Command, Args, RuntimeOptions) of
        {ok, Result} ->
            {ok, enrich_result(Result, TaskPackage)};
        {error, Result} ->
            {error, enrich_result(Result, TaskPackage)}
    end.

default_args(TaskPackage) ->
    ["run", build_prompt(TaskPackage)].

build_prompt(TaskPackage) ->
    Lines = [
        "You are a Loom worker. Complete exactly this task in the provided worktree.",
        "",
        section("Task", maps:get(title, TaskPackage, "")),
        section("Description", maps:get(description, TaskPackage, "")),
        section("Acceptance Criteria", format_list(maps:get(acceptance_criteria, TaskPackage, []))),
        section("Expected Files", format_list(maps:get(expected_files, TaskPackage, []))),
        section("Completion Requirements", maps:get(completion_requirements, TaskPackage, "Commit your changes on the task branch."))
    ],
    string:join([Line || Line <- Lines, Line =/= ""], "\n").

runtime_options(TaskPackage, Options) ->
    RuntimeOptions0 = maps:get(runtime_options, Options, #{}),
    RuntimeOptions1 = maybe_put(execution_id, Options, RuntimeOptions0),
    RuntimeOptions2 =
        case maps:get(worktree, TaskPackage, undefined) of
            undefined -> RuntimeOptions1;
            Worktree -> RuntimeOptions1#{cwd => Worktree}
        end,
    case maps:get(timeout_ms, Options, undefined) of
        undefined -> RuntimeOptions2;
        TimeoutMs -> RuntimeOptions2#{timeout_ms => TimeoutMs}
    end.

maybe_put(Key, Source, Target) ->
    case maps:get(Key, Source, undefined) of
        undefined -> Target;
        Value -> Target#{Key => Value}
    end.

enrich_result(Result, TaskPackage) ->
    Result#{
        task_id => maps:get(task_id, TaskPackage, undefined),
        branch => maps:get(branch, TaskPackage, undefined),
        worktree => maps:get(worktree, TaskPackage, undefined),
        adapter => ?MODULE
    }.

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
