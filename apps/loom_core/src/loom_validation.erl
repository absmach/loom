-module(loom_validation).

-include_lib("loom_store/include/loom_store.hrl").

-export([run/3, validate_task/3]).

run(Task = #task{}, Commands, Options) when is_list(Commands), is_map(Options) ->
    StartedAt = erlang:monotonic_time(millisecond),
    Cwd = maps:get(cwd, Options, Task#task.worktree),
    Runtime = maps:get(runtime, Options, loom_runtime),
    FailFast = maps:get(fail_fast, Options, true),
    case run_commands(Commands, Runtime, Cwd, Options, FailFast, []) of
        {ok, Results} ->
            {ok, result(succeeded, StartedAt, Results)};
        {error, Results} ->
            {error, result(failed, StartedAt, Results)}
    end.

validate_task(TaskPid, Commands, Options) ->
    Task = loom_task:get_task(TaskPid),
    case run(Task, Commands, Options) of
        {ok, Result} ->
            ok = loom_task:validation_result(TaskPid, succeeded, Result),
            {ok, Result};
        {error, Result} ->
            ok = loom_task:validation_result(TaskPid, failed, Result),
            {error, Result}
    end.

run_commands([], _Runtime, _Cwd, _Options, _FailFast, Acc) ->
    case lists:any(fun(#{status := Status}) -> Status =:= failed end, Acc) of
        true -> {error, lists:reverse(Acc)};
        false -> {ok, lists:reverse(Acc)}
    end;
run_commands([Spec | Rest], Runtime, Cwd, Options, FailFast, Acc) ->
    case normalize_command(Spec) of
        {ok, Command} ->
            Entry = execute(Command, Runtime, Cwd, Options),
            case maps:get(status, Entry) =:= failed andalso FailFast of
                true -> {error, lists:reverse([Entry | Acc])};
                false -> run_commands(Rest, Runtime, Cwd, Options, FailFast, [Entry | Acc])
            end;
        {error, Reason} ->
            Entry = #{status => failed, reason => Reason, command_spec => Spec},
            case FailFast of
                true -> {error, lists:reverse([Entry | Acc])};
                false -> run_commands(Rest, Runtime, Cwd, Options, FailFast, [Entry | Acc])
            end
    end.

normalize_command(#{command := Command} = Spec) ->
    {ok, #{
        name => maps:get(name, Spec, Command),
        command => Command,
        args => maps:get(args, Spec, []),
        timeout_ms => maps:get(timeout_ms, Spec, undefined),
        env => maps:get(env, Spec, undefined)
    }};
normalize_command({Command, Args}) when is_list(Args) ->
    normalize_command(#{command => Command, args => Args});
normalize_command(Spec) ->
    {error, {invalid_validation_command, Spec}}.

execute(Command, Runtime, Cwd, Options) ->
    RuntimeOptions0 = maps:get(runtime_options, Options, #{}),
    RuntimeOptions1 = maybe_put(cwd, Cwd, RuntimeOptions0),
    RuntimeOptions2 = maybe_put(timeout_ms, maps:get(timeout_ms, Command), RuntimeOptions1),
    RuntimeOptions = maybe_put(env, maps:get(env, Command), RuntimeOptions2),
    Base = #{
        name => maps:get(name, Command),
        command => maps:get(command, Command),
        args => maps:get(args, Command)
    },
    case Runtime:run(maps:get(command, Command), maps:get(args, Command), RuntimeOptions) of
        {ok, RuntimeResult} -> Base#{status => succeeded, runtime => RuntimeResult};
        {error, RuntimeResult} -> Base#{status => failed, runtime => RuntimeResult}
    end.

maybe_put(_Key, undefined, Map) -> Map;
maybe_put(Key, Value, Map) -> maps:put(Key, Value, Map).

result(Status, StartedAt, Commands) ->
    #{
        status => Status,
        source => local,
        commands => Commands,
        duration_ms => erlang:monotonic_time(millisecond) - StartedAt
    }.
